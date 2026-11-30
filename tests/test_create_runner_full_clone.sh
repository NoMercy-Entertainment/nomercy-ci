#!/usr/bin/env bash
# create_runner.sh must make a full clone of the macOS and Windows VM templates.
# A linked clone fails on LVM for VMs with an EFI disk (see runner_pool.sh).
# Runs the real create_runner.sh against stubbed Proxmox, ssh and GitHub tools.
# Needs jq.
# Usage: test_create_runner_full_clone.sh <repo-dir>
# shellcheck disable=SC2016  # stub bodies are single-quoted on purpose: they expand in the stub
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
touch "$W/calls"

stub pvesh 'echo "[]"'
stub qm 'echo "qm $*" >> "$S/calls"
case "$1" in
  guest) echo "[{\"ip-addresses\":[{\"ip-address-type\":\"ipv4\",\"ip-address\":\"10.0.0.9\"}]}]" ;;
esac; exit 0'
stub ssh 'cat > /dev/null; exit 0'
stub curl 'echo "{\"token\":\"t\"}"'
stub sleep 'exit 0'

for os in macos windows; do
    : > "$W/calls"
    PATH="$STUB:$PATH" bash "$W/repo/runners/create_runner.sh" "$os" 1 > "$W/$os.log" 2>&1 \
        || { echo "    $os run failed:"; tail -3 "$W/$os.log"; }
    clone=$(grep '^qm clone' "$W/calls")
    echo "    $os: ${clone:-no qm clone call}"
    if [[ " $clone " == *" --full "* ]]; then
        ok "$os template is cloned with --full"
    else
        bad "$os template is cloned without --full (linked clone)"
    fi
done

rm -rf "$W"
echo "failures: $FAILS"
exit $(( FAILS > 0 ))
