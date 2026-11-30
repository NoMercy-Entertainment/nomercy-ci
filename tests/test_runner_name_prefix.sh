#!/usr/bin/env bash
# create_runner.sh and destroy_runners.sh must use RUNNER_NAME_PREFIX, like
# runner_pool.sh does. destroy_runners.sh also removes runners that
# create_runner.sh named before it used the prefix (runner-<os>-<number>), but
# only in that exact shape: a name that merely starts with "runner-" stays.
# Runs the real scripts against stubbed Proxmox, ssh and GitHub tools. Needs jq.
# Usage: test_runner_name_prefix.sh <repo-dir>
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
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$STUB/$1"; chmod +x "$STUB/$1"; }
export S="$W"
env_file() {
    printf 'RUNNER_GH_TOKEN=dummy\nRUNNER_ORG=org\nRUNNER_VERSION=2.0.0\nRUNNER_GROUP=Default\n' > "$W/repo/.env"
    printf 'RUNNER_ID_MIN=5110\nRUNNER_ID_MAX=5179\n' >> "$W/repo/.env"
    [[ -n "$1" ]] && echo "RUNNER_NAME_PREFIX=$1" >> "$W/repo/.env"
}

# --- create_runner.sh names the runner with the prefix
env_file Phoenix
touch "$W/ids"
stub pvesh 'printf "["; sed "s/.*/{\"vmid\":&}/" "$S/ids" | paste -sd, - | tr -d "\n"; printf "]"'
stub pct 'case "$1" in
  config) [[ "$2" == 5000 ]] ;;
  clone)  echo "$3" >> "$S/ids" ;;
  exec)   echo "10.0.0.5" ;;
esac'
stub ssh 'if [[ " $* " == *" bash -s"* ]]; then cat >> "$S/register"; fi; exit 0'
stub curl 'echo "{\"token\":\"t\"}"'
stub sleep 'exit 0'
PATH="$STUB:$PATH" bash "$W/repo/runners/create_runner.sh" linux 1 > "$W/create.log" 2>&1 \
    || { echo "    create_runner.sh failed:"; tail -3 "$W/create.log"; }
name=$(grep -o -- '--name "[^"]*"' "$W/register" 2>/dev/null | head -1)
echo "    registered: ${name:-nothing}"
[[ "$name" =~ ^--name\ \"Phoenix-linux-[0-9]+\"$ ]] && ok "create_runner.sh names the runner Phoenix-linux-<vmid>" \
    || bad "create_runner.sh ignores RUNNER_NAME_PREFIX"

# --- destroy_runners.sh
# Guests in the runner range: pool runners, a runner from the old create_runner.sh,
# and names that only look like runners.
stub pct 'echo "pct $*" >> "$S/calls"
if [[ "$1" == config ]]; then
  case "$2" in
    5111) echo "hostname: Phoenix-linux-2" ;;
    5112) echo "hostname: runner-linux-5112" ;;
    5114) echo "hostname: runner-linux-build" ;;
    5115) echo "hostname: runner-linux-1-old" ;;
    5116) echo "hostname: Phoenixfoo-linux-3" ;;
    *) exit 2 ;;
  esac
fi; exit 0'
stub qm 'echo "qm $*" >> "$S/calls"
if [[ "$1" == config ]]; then
  case "$2" in
    5170) echo "name: Phoenix-windows-1" ;;
    5171) echo "name: runner-windows-template-copy" ;;
    *) exit 2 ;;
  esac
fi; exit 0'
stub curl 'echo "curl $*" >> "$S/calls"
[[ " $* " == *" -X DELETE "* ]] && exit 0
echo "{\"runners\":[
 {\"id\":1,\"name\":\"Phoenix-linux-2\",\"status\":\"online\"},
 {\"id\":2,\"name\":\"runner-linux-5112\",\"status\":\"offline\"},
 {\"id\":3,\"name\":\"runner-linux-build\",\"status\":\"online\"},
 {\"id\":4,\"name\":\"Phoenix-windows-1\",\"status\":\"offline\"},
 {\"id\":5,\"name\":\"Other-linux-1\",\"status\":\"online\"},
 {\"id\":6,\"name\":\"runner-linux-1-old\",\"status\":\"online\"},
 {\"id\":7,\"name\":\"Phoenix-linux-2x\",\"status\":\"online\"}]}"'
destroy() { : > "$W/calls"; PATH="$STUB:$PATH" bash "$W/repo/runners/destroy_runners.sh" "$1" > "$W/destroy.log" 2>&1; }
deleted()   { grep -oE 'DELETE .*runners/[0-9]+$' "$W/calls" | grep -oE '[0-9]+$' | sort -n | paste -sd, -; }
destroyed() { grep -oE '^(pct|qm) destroy [0-9]+' "$W/calls" | awk '{print $3}' | sort -n | paste -sd, -; }
check() {  # check <label> <want deleted> <want destroyed>
    local d g
    d=$(deleted); g=$(destroyed)
    [[ "$d" == "$2" ]] && ok "$1: deregisters runners [$d]" || bad "$1: deregisters [$d], want [$2]"
    [[ "$g" == "$3" ]] && ok "$1: destroys guests [$g]" || bad "$1: destroys [$g], want [$3]"
}

destroy linux
check "Phoenix, linux" "1,2" "5111,5112"

destroy all
check "Phoenix, all" "1,2,4" "5111,5112,5170"

# Without RUNNER_NAME_PREFIX the prefix is "runner": the old names, nothing else.
env_file ""
destroy linux
check "default prefix, linux" "2" "5112"

rm -rf "$W"
echo "failures: $FAILS"
exit $(( FAILS > 0 ))
