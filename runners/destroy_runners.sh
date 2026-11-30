#!/usr/bin/env bash
# Destroy all runner VMs and deregister from GitHub
#
# Usage:
#   ./runners/destroy_runners.sh              # destroy all
#   ./runners/destroy_runners.sh linux         # destroy linux runners only
#   ./runners/destroy_runners.sh --vm 5103     # destroy specific VMID
#
# all and <os> remove the runners named <RUNNER_NAME_PREFIX>-<os>-<number>,
# pool runners included, plus older runner-<os>-<number> ones. A running pool
# starts its slots again.

set -Eeuo pipefail

CI_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${CI_ROOT}/config.sh"
source "${CI_ROOT}/lib/util.sh"

RUN_DIR="/tmp/nomercy-runner-destroy-$$"
mkdir -p "$RUN_DIR"
export RUN_DIR

FILTER="${1:-all}"

[[ -n "$RUNNER_GH_TOKEN" ]] || die "RUNNER_GH_TOKEN not set."

########################################
# Runner names
########################################

# runner_name_regex <os_regex>: the names this script may remove, as an ERE.
# runner_pool.sh and create_runner.sh name runners
# <RUNNER_NAME_PREFIX>-<os>-<number> (the slot, or the VMID). Runners that
# create_runner.sh made before it used RUNNER_NAME_PREFIX are named
# runner-<os>-<number>, so those match too, but only in that exact shape: a
# name that merely starts with "runner-", like a template, is left alone.
runner_name_regex() {
    local os_re=$1
    local prefix_re
    prefix_re=$(printf '%s' "$RUNNER_NAME_PREFIX" | sed 's/[][\.^$*+?(){}|/]/\\&/g')
    if [[ "$RUNNER_NAME_PREFIX" != "runner" ]]; then
        prefix_re="(${prefix_re}|runner)"
    fi
    printf '^%s-%s-[0-9]+$' "$prefix_re" "$os_re"
}

########################################
# Deregister runners from GitHub
########################################

# deregister_github_runners <filter> [prefix|exact|regex]
# prefix (default): names starting with <filter>. exact: the one name equal to
# <filter>. regex: names matching the ERE <filter>.
deregister_github_runners() {
    local name_filter="${1:-runner-}"
    local mode="${2:-prefix}"

    log "Fetching registered runners from GitHub..."
    local runners
    runners=$(curl -sS \
        -H "Authorization: Bearer ${RUNNER_GH_TOKEN}" \
        "https://api.github.com/orgs/${RUNNER_ORG}/actions/runners?per_page=100" \
        | jq -r --arg f "$name_filter" --arg mode "$mode" \
            '.runners[]
             | select(if $mode == "exact" then .name == $f
                      elif $mode == "regex" then (.name | test($f))
                      else (.name | startswith($f)) end)
             | "\(.id) \(.name) \(.status)"')

    if [[ -z "$runners" ]]; then
        log "No matching runners found in GitHub."
        return
    fi

    while IFS=' ' read -r id name status; do
        log "Deregistering ${name} (ID ${id}, ${status})..."
        curl -sS -X DELETE \
            -H "Authorization: Bearer ${RUNNER_GH_TOKEN}" \
            "https://api.github.com/orgs/${RUNNER_ORG}/actions/runners/${id}" \
            || log "Warning: failed to deregister ${name}"
    done <<< "$runners"
}

########################################
# Destroy Proxmox VMs and LXC containers
########################################

# destroy_runner_resources <name_regex>: destroy the LXCs and VMs in the runner
# ID range whose hostname or name matches the ERE.
destroy_runner_resources() {
    local name_re=$1

    log "Finding runner LXCs in range ${RUNNER_ID_MIN}-${RUNNER_ID_MAX}..."
    for ((id=RUNNER_ID_MIN; id<=RUNNER_ID_MAX; id++)); do
        # Check LXC
        if pct config "$id" >/dev/null 2>&1; then
            local ct_name
            ct_name=$(pct config "$id" | awk '/^hostname:/{print $2}')
            if [[ "$ct_name" =~ $name_re ]]; then
                log "Destroying LXC ${id} (${ct_name})..."
                pct stop "$id" --timeout 10 2>/dev/null || true
                pct destroy "$id" --purge 2>/dev/null || true
            fi
        fi
        # Check VM
        if qm config "$id" >/dev/null 2>&1; then
            local vm_name
            vm_name=$(qm config "$id" | grep '^name:' | awk '{print $2}')
            if [[ "$vm_name" =~ $name_re ]]; then
                log "Destroying VM ${id} (${vm_name})..."
                qm stop "$id" --timeout 15 2>/dev/null || true
                qm destroy "$id" --purge 1 2>/dev/null || true
            fi
        fi
    done
}

########################################
# Main
########################################

case "$FILTER" in
    --vm)
        # Linux runners are LXCs and macOS/Windows runners are VMs, in the same
        # ID range: find out which one the ID is, and fail when it is neither.
        vmid="${2:?Usage: $0 --vm <VMID>}"
        if pct config "$vmid" >/dev/null 2>&1; then
            name=$(pct config "$vmid" | awk '/^hostname:/{print $2}')
            [[ -z "$name" ]] || deregister_github_runners "$name" exact
            log "Destroying LXC ${vmid} (${name})..."
            pct stop "$vmid" --timeout 10 2>/dev/null || true
            pct destroy "$vmid" --purge
        elif qm config "$vmid" >/dev/null 2>&1; then
            name=$(qm config "$vmid" | awk '/^name:/{print $2}')
            [[ -z "$name" ]] || deregister_github_runners "$name" exact
            log "Destroying VM ${vmid} (${name})..."
            qm stop "$vmid" --timeout 15 2>/dev/null || true
            qm destroy "$vmid" --purge 1
        else
            die "No LXC or VM with ID ${vmid}"
        fi
        ;;
    linux|macos|windows)
        name_re=$(runner_name_regex "$FILTER")
        deregister_github_runners "$name_re" regex
        destroy_runner_resources "$name_re"
        ;;
    all)
        name_re=$(runner_name_regex "(linux|macos|windows)")
        deregister_github_runners "$name_re" regex
        destroy_runner_resources "$name_re"
        ;;
    *)
        die "Usage: $0 <all|linux|macos|windows|--vm VMID>"
        ;;
esac

log "Done."
