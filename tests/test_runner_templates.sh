#!/usr/bin/env bash
# Tests for AUD-9000, AUD-9001, AUD-9006. Usage: test_runner_templates.sh <repo-dir>
# ok() always returns 0, so "check && ok || bad" is a safe if/else (SC2015).
# Stub bodies are single-quoted on purpose: they expand inside the stub (SC2016).
# shellcheck disable=SC2015,SC2016
set -u
REPO=$1
FAILS=0
ok()   { echo "PASS: $*"; }
bad()  { echo "FAIL: $*"; FAILS=$((FAILS+1)); }
STUB=$(mktemp -d)
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$STUB/$1"; chmod +x "$STUB/$1"; }

# --- AUD-9000: a failed base apt-get install must stop the Linux template build
stub lsb_release 'echo "Ubuntu 24.04"'
stub apt-get 'case " $* " in *" apache2 "*) exit 100;; *) exit 0;; esac'
stub systemctl 'exit 0'
stub locale-gen 'exit 0'
stub add-apt-repository 'exit 0'
out=$(PATH="$STUB:$PATH" bash "$REPO/runners/install_linux_runner.sh" 2>&1); rc=$?
if [[ $rc -ne 0 && "$out" != *"Installing Docker"* ]]; then
    ok "AUD-9000 build stops (rc=$rc) before Docker"
else
    bad "AUD-9000 build went on after apt-get install failed (rc=$rc)"
fi

# --- AUD-9001: the license line must not fail on SIGPIPE, and must fail when sdkmanager fails
lic_line=$(grep -m1 'sdkmanager --licenses' "$REPO/runners/install_linux_runner.sh")
mac_line=$(grep -m1 'sdkmanager --licenses' "$REPO/runners/install_macos_runner.sh")
[[ "$lic_line" == "$mac_line" ]] && ok "AUD-9001 Linux and macOS use the same license line" \
    || bad "AUD-9001 Linux and macOS license lines differ"
stub sdkmanager 'read -r _; sleep 0.2; exit 0'
PATH="$STUB:$PATH" bash -c "set -Eeuo pipefail; $lic_line; echo REACHED" | grep -q REACHED \
    && ok "AUD-9001 SIGPIPE on yes does not abort" || bad "AUD-9001 SIGPIPE on yes aborts the script"
stub sdkmanager 'read -r _; exit 7'
if PATH="$STUB:$PATH" bash -c "set -Eeuo pipefail; $lic_line; echo REACHED" | grep -q REACHED; then
    bad "AUD-9001 a real sdkmanager failure is swallowed"
else
    ok "AUD-9001 a real sdkmanager failure still stops the script"
fi

# --- AUD-9006: macOS build without passwordless sudo must stop early with a clear message
stub sw_vers 'echo 14.0'
stub sudo 'exit 1'
stub xcode-select 'echo "xcode-select $*" >> '"$STUB"'/calls; exit 0'
out=$(PATH="$STUB:$PATH" bash "$REPO/runners/install_macos_runner.sh" 2>&1); rc=$?
if [[ $rc -ne 0 && "$out" == *"passwordless sudo"* && ! -f "$STUB/calls" ]]; then
    ok "AUD-9006 stops before any install when sudo -n is unavailable"
else
    bad "AUD-9006 no early sudo check (rc=$rc)"
fi
grep -q 'sudo -n mkdir -p /opt/actions-runner' "$REPO/runners/install_macos_runner.sh" \
    && ok "AUD-9006 /opt/actions-runner is created with sudo" \
    || bad "AUD-9006 /opt/actions-runner is created without sudo"

rm -rf "$STUB"
echo "failures: $FAILS"
exit $(( FAILS > 0 ))
