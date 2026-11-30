#!/usr/bin/env bash
# run_matrix.sh with a Windows template that does not exist: the run must still
# reach the summary, report that platform as FAIL, and exit non-zero.
# Runs the real run_matrix.sh against stubbed Proxmox tools. Needs GNU grep
# (lxc_get_ip uses grep -P).
# Usage: test_matrix_missing_win_template.sh <repo-dir>
# shellcheck disable=SC2016  # stub bodies are single-quoted on purpose: they expand in the stub
set -u
SRC=$1
FAILS=0
ok()  { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; FAILS=$((FAILS+1)); }
W=$(mktemp -d); STUB="$W/stub"; mkdir -p "$STUB"
cp -r "$SRC/." "$W/repo"
# Own artifact dir, not the NFS mount.
sed -i "s#^ARTIFACT_ROOT=.*#ARTIFACT_ROOT=\"$W/artifacts\"#" "$W/repo/config.sh"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$STUB/$1"; chmod +x "$STUB/$1"; }
export S="$W"

stub pvesh 'echo "[]"'
stub jq 'cat >/dev/null'
stub sleep 'exit 0'
stub curl 'exit 0'
stub ssh 'exit 0'
stub scp 'exit 0'
# Every LXC clone works and gets an address.
stub pct 'case "$1" in
  exec) echo "    inet 10.0.0.5/24 brd 10.0.0.255 scope global eth0" ;;
esac; exit 0'
# Windows template 3000 (win10) exists; 3001 (win11) does not.
stub qm 'echo "qm $*" >> "$S/qm-calls"
case "$1" in
  config) [[ "$2" == 3001 ]] && exit 2 ;;
  guest)  echo "[]" ;;
esac; exit 0'

PATH="$STUB:$PATH" timeout 120 bash "$W/repo/run_matrix.sh" v0.0.1-test > "$W/out" 2>&1
rc=$?
grep -E '\| (PASS|FAIL|NO RESULT)' "$W/out" | sed 's/^\[[0-9:]*\] */    /'

if grep -q 'TEST MATRIX RESULTS' "$W/out"; then
    ok "the run reaches the summary"
else
    bad "the run stops before the summary"; tail -3 "$W/out" | sed 's/^/    /'
fi
if grep -qE 'win11 +\| FAIL' "$W/out"; then
    ok "win11 (missing template) is reported as FAIL"
else
    bad "win11 (missing template) is not in the summary"
fi
if grep -q '^qm clone 3001' "$W/qm-calls" 2>/dev/null; then
    bad "a clone of the missing template was attempted"
else
    ok "no clone of the missing template"
fi
if [[ $rc -ne 0 ]]; then
    ok "the run fails (rc=$rc)"
else
    bad "the run passes with a missing template"
fi

rm -rf "$W"
echo "failures: $FAILS"
exit $(( FAILS > 0 ))
