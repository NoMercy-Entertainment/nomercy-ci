#!/usr/bin/env bash
# Test for AUD-9007: with another exportable pool on the host, the script must
# import the zroot pool from /dev/nbd0, and only that one.
# Usage (privileged container, for mknod): test_freebsd_import.sh <repo-dir>
# ok() always returns 0, so "check && ok || bad" is a safe if/else (SC2015).
# Stub bodies are single-quoted on purpose: they expand inside the stub (SC2016).
# shellcheck disable=SC2015,SC2016
set -u
REPO=$1
FAILS=0
ok()  { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; FAILS=$((FAILS+1)); }
W=$(mktemp -d); STUB="$W/stub"; mkdir -p "$STUB"
for i in 1 2 3 4; do [[ -b /dev/nbd0p$i ]] || mknod /dev/nbd0p$i b 43 $i; done

# zpool stub: a global scan sees the host's "tank" first, then the image's zroot.
# A scan limited with -d to the nbd partitions sees only the zroot.
cat > "$STUB/zpool" <<'Z'
#!/usr/bin/env bash
echo "zpool $*" >> "$CALLS"
[[ "$1" == import ]] || exit 0
shift
if [[ $# -eq 0 ]]; then
    printf '   pool: tank\n     id: 1111\n  state: ONLINE\n\n   pool: zroot\n     id: 2222\n  state: ONLINE\n'
    exit 0
fi
only_d=1; for a in "$@"; do [[ "$a" == -d || "$a" == /dev/nbd0p* ]] || only_d=0; done
if (( only_d )); then printf '   pool: zroot\n     id: 2222\n  state: ONLINE\n'; fi
exit 0
Z
chmod +x "$STUB/zpool"
export CALLS="$W/calls"

# The import section: from after `sleep 3` up to the zpool import under the alias.
block=$(awk '/^sleep 3$/{f=1; next} f{print} f && /POOL_ALIAS"$/{exit}' "$REPO/ffmpeg-verify/provision-freebsd-vm.sh")
PATH="$STUB:$PATH" bash -c "set -euo pipefail; IMAGE=img; MNT=$W/mnt; POOL_ALIAS=fbverify; $block" > "$W/out" 2>&1
rc=$?
final=$(grep -E 'fbverify$' "$CALLS" | tail -1)
echo "    final import: $final"
[[ $rc -eq 0 ]] && ok "section runs (rc=0)" || { bad "section failed (rc=$rc)"; cat "$W/out"; }
[[ "$final" == *" 2222 fbverify" ]] && ok "imports the image's zroot (2222)" || bad "imports the wrong pool"
[[ "$final" == *"-d /dev/nbd0p"* ]] && ok "import is limited to /dev/nbd0" || bad "import is not limited to /dev/nbd0"
if grep -qx 'zpool import' "$CALLS"; then bad "a global scan still runs"; else ok "no global scan"; fi

# Two zroot pools on nbd0 (a corrupt or doubled image) must be refused, not guessed.
sed -i 's/^if (( only_d )); then printf .*/if (( only_d )); then printf "   pool: zroot\\n     id: 2222\\n\\n   pool: zroot\\n     id: 3333\\n"; fi/' "$STUB/zpool"
: > "$CALLS"
PATH="$STUB:$PATH" bash -c "set -euo pipefail; IMAGE=img; MNT=$W/mnt; POOL_ALIAS=fbverify; $block" > "$W/out" 2>&1
rc=$?
if [[ $rc -ne 0 ]] && ! grep -q 'fbverify$' "$CALLS"; then ok "two zroot pools: refused, nothing imported"
else bad "two zroot pools: rc=$rc, imported anyway"; fi
rm -rf "$W"
echo "failures: $FAILS"
exit $(( FAILS > 0 ))
