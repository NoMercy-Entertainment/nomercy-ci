#!/usr/bin/env bash
# Test for AUD-9009: re-running the deploy step keeps host-only files.
# Usage: test_host_sync.sh <repo-dir>   (needs rsync)
# ok() always returns 0, so "check && ok || bad" is a safe if/else (SC2015).
# Stub bodies are single-quoted on purpose: they expand inside the stub (SC2016).
# shellcheck disable=SC2015,SC2016
set -u
REPO=$1
FAILS=0
ok()  { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; FAILS=$((FAILS+1)); }
W=$(mktemp -d)
mkdir -p "$W/src" "$W/host"
cp -r "$REPO/." "$W/src/"
rm -f "$W/src/.env"; rm -rf "$W/src/.ssh"

# The deploy block of step 3, run with SCRIPT_DIR and CI_ROOT pointed at temp dirs.
block=$(awk '/^# 3\. Deploy CI scripts/{f=1} /^# 4\. /{f=0} f' "$REPO/setup/setup_proxmox_host.sh" \
    | grep -v -E '^SCRIPT_DIR=|^find ')
run_deploy() { SCRIPT_DIR="$W/src" CI_ROOT="$W/host" bash -c "set -Eeuo pipefail; log(){ :; }; $block"; }

# First install: the host gets a webhook env to edit.
run_deploy
[[ -f "$W/host/webhook/webhook_server.env" ]] && ok "first install creates webhook_server.env" \
    || bad "first install leaves no webhook_server.env"

# The host now has its own secrets.
echo "RUNNER_GH_TOKEN=host-token" > "$W/host/.env"
mkdir -p "$W/host/.ssh"; echo key > "$W/host/.ssh/ci_ed25519"
echo "GITHUB_SECRET=host-edited" > "$W/host/webhook/webhook_server.env"
echo stale > "$W/host/stale-file.sh"

run_deploy
[[ -f "$W/host/.env" ]] && ok ".env survives a re-run" || bad ".env deleted by a re-run"
[[ -f "$W/host/.ssh/ci_ed25519" ]] && ok ".ssh key survives a re-run" || bad ".ssh key deleted by a re-run"
grep -q host-edited "$W/host/webhook/webhook_server.env" 2>/dev/null \
    && ok "edited webhook secret survives a re-run" || bad "edited webhook secret overwritten or deleted"
[[ ! -f "$W/host/stale-file.sh" ]] && ok "--delete still removes files gone from the repo" \
    || bad "--delete no longer removes stale files"
rm -rf "$W"
echo "failures: $FAILS"
exit $(( FAILS > 0 ))
