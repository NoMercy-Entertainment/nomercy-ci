#!/usr/bin/env bash
# Tests for AUD-9010 (parallel jobs share a CTID) and AUD-9011 (a job that dies
# records nothing and the run still passes). Runs the real run_matrix.sh against
# stubbed Proxmox tools. Needs GNU grep (lxc_get_ip uses grep -P).
# Usage: test_matrix.sh <repo-dir>
# ok() always returns 0, so "check && ok || bad" is a safe if/else (SC2015).
# Stub bodies are single-quoted on purpose: they expand inside the stub (SC2016).
# shellcheck disable=SC2015,SC2016
set -u
SRC=$1
FAILS=0
ok()  { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; FAILS=$((FAILS+1)); }

setup() {
    W=$(mktemp -d); STUB="$W/stub"; mkdir -p "$STUB" "$W/ct"
    cp -r "$SRC/." "$W/repo"
    # Linux only: the Windows legs need qemu-guest-agent output, out of scope here.
    sed -i '/\["win1[01]"\]=/d' "$W/repo/config.sh"
    # Own artifact dir per case: RUN_ID has one-second resolution.
    sed -i "s#^ARTIFACT_ROOT=.*#ARTIFACT_ROOT=\"$W/artifacts\"#" "$W/repo/config.sh"
    stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$STUB/$1"; chmod +x "$STUB/$1"; }
    stub pvesh 'echo "[]"'
    stub jq 'cat >/dev/null'
    stub sleep 'exit 0'
    stub curl 'exit 0'
    stub ssh 'exit 0'
    stub scp "case \"\$*\" in *install_fedora.sh*) [[ -n \"\${FAIL_FEDORA_SCP:-}\" ]] && exit 1;; esac; exit 0"
    # pct clone refuses an ID that is already taken, like Proxmox does.
    stub pct "
case \"\$1\" in
  clone) if [[ -e $W/ct/\$3 ]]; then echo \"CT \$3 already exists\" >&2; exit 255; fi
         touch $W/ct/\$3; echo \$3 >> $W/clones ;;
  exec)  echo \"    inet 10.0.0.\$((\$2 - 3999))/24 brd 10.0.0.255 scope global eth0\" ;;
esac
exit 0"
}
run() { PATH="$STUB:$PATH" timeout 60 bash "$W/repo/run_matrix.sh" v0.0.1-test > "$W/out" 2>&1; echo $?; }
results() { grep -E '\| (PASS|FAIL|NO RESULT)' "$W/out" | sed 's/^\[[0-9:]*\] */    /'; }

# --- AUD-9010: four parallel distros, every install works: all four must pass.
setup
rc=$(run)
distinct=$(sort -u "$W/clones" 2>/dev/null | wc -l)
results
echo "    clones: $(tr '\n' ' ' < "$W/clones" 2>/dev/null)"
[[ $distinct -eq 4 ]] && ok "AUD-9010 four distinct CTIDs" || bad "AUD-9010 only ${distinct} distinct CTIDs"
[[ $rc -eq 0 ]] && ok "AUD-9010 healthy matrix passes" || bad "AUD-9010 healthy matrix fails (rc=$rc)"
rm -rf "$W"

# --- AUD-9011: the fedora scp fails; the run must fail and name fedora.
setup
rc=$(FAIL_FEDORA_SCP=1 run)
results
[[ $rc -ne 0 ]] && ok "AUD-9011 failed scp fails the run (rc=$rc)" || bad "AUD-9011 run passed with a failed scp"
grep -qE 'fedora +\| (FAIL|NO RESULT)' "$W/out" && ok "AUD-9011 fedora is reported" || bad "AUD-9011 fedora missing from the summary"
rm -rf "$W"

# --- AUD-9011: the summary with an empty results.txt must exit non-zero.
setup
summary=$(awk '/^# Summary table/{f=1} f' "$W/repo/run_matrix.sh")
RES="$W/results.txt"; : > "$RES"
bash -c "source '$W/repo/config.sh'; log(){ echo \"\$*\"; }; RESULTS_FILE='$RES'; RUN_DIR='$W'; $summary" > "$W/out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok "AUD-9011 empty results.txt fails (rc=$rc)" || bad "AUD-9011 empty results.txt passes"
rm -rf "$W"

echo "failures: $FAILS"
exit $(( FAILS > 0 ))
