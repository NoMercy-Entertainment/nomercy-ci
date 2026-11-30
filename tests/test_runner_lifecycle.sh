#!/usr/bin/env bash
# Tests for AUD-9003 (create_runner.sh reuses names) and AUD-9005
# (destroy_runners.sh --vm ignores LXCs). Needs jq.
# Usage: test_runner_lifecycle.sh <repo-dir>
# ok() always returns 0, so "check && ok || bad" is a safe if/else (SC2015).
# Stub bodies are single-quoted on purpose: they expand inside the stub (SC2016).
# shellcheck disable=SC2015,SC2016
set -u
SRC=$1
FAILS=0
ok()  { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; FAILS=$((FAILS+1)); }
W=$(mktemp -d); STUB="$W/stub"; mkdir -p "$STUB"
cp -r "$SRC/." "$W/repo"
printf 'RUNNER_GH_TOKEN=dummy\nRUNNER_ORG=org\nRUNNER_VERSION=2.0.0\nRUNNER_GROUP=Default\n' > "$W/repo/.env"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$STUB/$1"; chmod +x "$STUB/$1"; }
export S="$W"
touch "$W/ids" "$W/calls"

# --- AUD-9003: two runs of create_runner.sh linux 1
stub pvesh 'printf "["; sed "s/.*/{\"vmid\":&}/" "$S/ids" | paste -sd, - | tr -d "\n"; printf "]"'
stub pct 'echo "pct $*" >> "$S/calls"
case "$1" in
  config) [[ "$2" == 5000 ]] && exit 0; grep -qx "$2" "$S/ids" ;;
  clone)  echo "$3" >> "$S/ids" ;;
  exec)   echo "10.0.0.5" ;;
esac'
stub ssh 'if [[ " $* " == *" bash -s"* ]]; then cat >> "$S/register"; echo "---" >> "$S/register"; fi; exit 0'
stub curl 'echo "{\"token\":\"t\"}"'
stub sleep 'exit 0'
for run in 1 2; do
    PATH="$STUB:$PATH" bash "$W/repo/runners/create_runner.sh" linux 1 > "$W/create$run.log" 2>&1 \
        || { echo "    run $run failed:"; tail -3 "$W/create$run.log"; }
done
names=$(grep -o -- '--name "[^"]*"' "$W/register" | sort -u)
echo "    names: $(echo "$names" | tr '\n' ' ')"
[[ $(echo "$names" | grep -c .) -eq 2 ]] && ok "AUD-9003 two runs register two names" \
    || bad "AUD-9003 two runs register the same name"
grep -q -- '--replace' "$W/register" && bad "AUD-9003 still registers with --replace" \
    || ok "AUD-9003 no --replace for persistent runners"

# --- AUD-9005: destroy_runners.sh --vm
# 5112 is an LXC runner, 5170 a VM runner, 5999 does not exist.
stub pct 'echo "pct $*" >> "$S/calls"
case "$1" in
  config) [[ "$2" == 5112 ]] || exit 2; echo "hostname: runner-linux-5112" ;;
esac; exit 0'
stub qm 'echo "qm $*" >> "$S/calls"
case "$1" in
  config) [[ "$2" == 5170 ]] || exit 2; echo "name: runner-windows-5170" ;;
  destroy) [[ "$2" == 5170 ]] || exit 2 ;;
esac; exit 0'
stub curl 'echo "curl $*" >> "$S/calls"
[[ " $* " == *" -X DELETE "* ]] && exit 0
echo "{\"runners\":[{\"id\":1,\"name\":\"runner-linux-5112\",\"status\":\"offline\"},{\"id\":2,\"name\":\"runner-linux-51120\",\"status\":\"online\"},{\"id\":3,\"name\":\"runner-windows-5170\",\"status\":\"offline\"}]}"'
d() { : > "$W/calls"; PATH="$STUB:$PATH" bash "$W/repo/runners/destroy_runners.sh" --vm "$1" > "$W/destroy.log" 2>&1; echo $?; }

rc=$(d 5112)
grep -q '^pct destroy 5112' "$W/calls" && ok "AUD-9005 LXC id: pct destroy" || bad "AUD-9005 LXC id: no pct destroy"
grep -q 'DELETE.*runners/1$' "$W/calls" && ok "AUD-9005 LXC id: deregisters runner-linux-5112" \
    || bad "AUD-9005 LXC id: not deregistered"
grep -q 'DELETE.*runners/2$' "$W/calls" && bad "AUD-9005 deregistered runner-linux-51120 too (prefix match)" \
    || ok "AUD-9005 exact name only"
[[ $rc -eq 0 ]] && ok "AUD-9005 LXC id: exit 0" || bad "AUD-9005 LXC id: exit $rc"

rc=$(d 5170)
grep -q '^qm destroy 5170' "$W/calls" && grep -q 'DELETE.*runners/3$' "$W/calls" \
    && ok "AUD-9005 VM id: qm destroy + deregister" || bad "AUD-9005 VM id: not handled"

rc=$(d 5999)
[[ $rc -ne 0 ]] && ok "AUD-9005 unknown id fails (rc=$rc)" || bad "AUD-9005 unknown id exits 0"

rm -rf "$W"
echo "failures: $FAILS"
exit $(( FAILS > 0 ))
