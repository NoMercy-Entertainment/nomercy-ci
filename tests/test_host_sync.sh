#!/usr/bin/env bash
# Tests for setup_proxmox_host.sh: re-running the deploy step keeps host-only
# files (AUD-9009), the webhook service is enabled only with a usable secret,
# and the webhook env file stays out of git.
# Usage: test_host_sync.sh <repo-dir>   (needs rsync and git; <repo-dir> must be
# a git checkout)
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

# Step 6 enables the webhook service only once a usable secret is set. Run the
# real block with cp and systemctl stubbed, and see whether it enables it.
step6=$(awk '/^# 6\. Install and enable webhook service/{f=1} /^# Done/{f=0} f' "$REPO/setup/setup_proxmox_host.sh")
enables() {  # enables <GITHUB_SECRET line>: exit 0 if step 6 enables the service
    printf '%s\nWEBHOOK_PORT=9000\n' "$1" > "$W/host/webhook/webhook_server.env"
    : > "$W/systemctl.calls"
    CI_ROOT="$W/host" CALLS="$W/systemctl.calls" bash -c "set -Eeuo pipefail
        log(){ :; }; cp(){ :; }; systemctl(){ echo \"\$*\" >> \"\$CALLS\"; }
        $step6"
    grep -q '^enable --now nomercy-ci' "$W/systemctl.calls"
}
long=$(printf 'k%.0s' $(seq 1 32))
enables "GITHUB_SECRET=" && bad "an empty secret enables the service" || ok "an empty secret keeps the service off"
enables "GITHUB_SECRET=CHANGE_ME" && bad "CHANGE_ME enables the service" || ok "CHANGE_ME keeps the service off"
enables "GITHUB_SECRET=short-secret" && bad "a 12-character secret enables the service" \
    || ok "a secret shorter than 16 characters keeps the service off"
enables "GITHUB_SECRET=fifteen-chars-x" && bad "a 15-character secret enables the service" \
    || ok "a 15-character secret keeps the service off"
enables "GITHUB_SECRET=sixteen-chars-xy" && ok "a 16-character secret enables the service" \
    || bad "a 16-character secret keeps the service off"
enables "GITHUB_SECRET=${long}" && ok "a 32-character secret enables the service" \
    || bad "a 32-character secret keeps the service off"
rm -f "$W/host/webhook/webhook_server.env"; : > "$W/systemctl.calls"
if CI_ROOT="$W/host" CALLS="$W/systemctl.calls" bash -c "set -Eeuo pipefail
        log(){ :; }; cp(){ :; }; systemctl(){ echo \"\$*\" >> \"\$CALLS\"; }
        $step6" && ! grep -q '^enable' "$W/systemctl.calls"; then
    ok "a missing env file keeps the service off without aborting the setup"
else
    bad "a missing env file aborts the setup or enables the service"
fi

# The real env file lives on the host only: git must neither track nor accept it.
if command -v git >/dev/null 2>&1 && git -C "$REPO" -c safe.directory='*' rev-parse --git-dir >/dev/null 2>&1; then
    git -C "$REPO" -c safe.directory='*' ls-files --error-unmatch webhook/webhook_server.env >/dev/null 2>&1 \
        && bad "webhook/webhook_server.env is tracked by git" || ok "webhook/webhook_server.env is not tracked"
    git -C "$REPO" -c safe.directory='*' check-ignore -q webhook/webhook_server.env \
        && ok "webhook/webhook_server.env is ignored" || bad "webhook/webhook_server.env is not ignored"
else
    bad "the git checks need git and a git checkout as <repo-dir>"
fi
rm -rf "$W"
echo "failures: $FAILS"
exit $(( FAILS > 0 ))
