#!/usr/bin/env bash
# Test for AUD-9002: a slot whose spawn keeps failing must back off.
# Usage: test_runner_pool.sh <repo-dir>
# ok() always returns 0, so "check && ok || bad" is a safe if/else (SC2015).
# Stub bodies are single-quoted on purpose: they expand inside the stub (SC2016).
# shellcheck disable=SC2015,SC2016
set -u
SRC=$1
WORK=$(mktemp -d)
cp -r "$SRC/." "$WORK/repo"
STUB="$WORK/stub"; mkdir -p "$STUB"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$STUB/$1"; chmod +x "$STUB/$1"; }

cat > "$WORK/repo/.env" <<'ENV'
RUNNER_GH_TOKEN=dummy
RUNNER_ORG=dummy
POOL_LINUX=1
POOL_BACKOFF_BASE=1
POOL_BACKOFF_MAX=4
ENV
# Template 5000 exists; nothing else does; every clone fails.
stub pct 'if [[ "$1" == config && "$2" == 5000 ]]; then exit 0; fi; exit 1'
stub qm 'exit 1'
stub flock 'shift 2; exec "$@"'
# Pool sleeps (15 s per spawn, 10 s per loop, 10-40 s clone retries) run 100x faster.
stub sleep 'exec /bin/sleep "$(awk -v s="$1" "BEGIN{print s/100}")"'

PATH="$STUB:$PATH" timeout -s KILL 20 bash "$WORK/repo/runners/runner_pool.sh" linux 1 > "$WORK/out.log" 2>&1 < /dev/null; pkill -KILL -f "repo/runners/runner_pool.sh" 2>/dev/null
spawns=$(grep -c 'Spawning' "$WORK/out.log")
echo "spawns in 20 s: $spawns"
grep -E 'next try in' "$WORK/out.log" | sed 's/^/    /' | head -8
rm -rf "$WORK"
# Backoff 1,2,4,4,4 s plus ~1 s of scaled clone retries per try: about 6 spawns.
# Without backoff a failing slot respawns every ~1.5 s here: well over 10.
if (( spawns >= 1 && spawns <= 8 )); then echo "PASS: AUD-9002 bounded respawns"; exit 0; fi
echo "FAIL: AUD-9002 unbounded respawns"; exit 1
