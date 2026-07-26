#!/bin/bash
# Applies the one-byte Rosetta fix to the Dune: Awakening server binary inside the
# unpacked containerd layers of a colima VM.
#
# WHY: Rosetta for Linux cannot execute unaligned atomics. UE5's push-model
# replication runs `lock incl (%rdi,%rax,2)` on a counter array with a 2-byte
# stride. At RepIndex 7 the 4-byte operand lands on base+14 and straddles a
# 16-byte boundary, which raises SIGBUS. On real x86 this is merely a slow split
# lock; on macOS the XNU kernel emulates it for Rosetta; a Linux guest kernel has
# no such emulation. Result: Survival_1 (Hagga Basin) crashes deterministically
# ~50 ms after "Server farm is READY". See docs/sigbus-analysis.md.
#
# THE FIX: replace the lock prefix with a NOP at module offset 0x9fe1f19.
# f0 ff 04 47  ->  90 ff 04 47   ("lock incl" becomes "nop; incl")
# Trade-off: the dirty counter loses atomicity. For a small PvE server that is
# irrelevant; on a busy server it could in principle drop a replication update.
#
# SCOPE: verified against build 2051294-0-shipping. A different build will have a
# different offset — the script refuses to touch anything it does not recognise.
# The patch lives only in the unpacked layers, so re-run it after any cluster
# rebuild or image re-import.
#
# Usage:  ./dune-patch.sh          apply (idempotent)
#         ./dune-patch.sh revert   restore the original lock prefix

set -u

OFFSET=167649049          # 0x9fe1f19
ORIG_BYTE='f0'            # lock prefix
PATCHED_BYTE='90'         # nop
SNAPROOT=/var/lib/rancher/k3s/agent/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots
REL=home/dune/server/DuneSandbox/Binaries/Linux/DuneSandboxServer-Linux-Shipping

# Known hashes for build 2051294-0-shipping (size 374076568 bytes).
# The script does not depend on these — it verifies the surrounding code bytes,
# which is more robust — but they let you confirm you have the same file we did.
#   original: 2d3664a31d3ccffd931c9a6199e74c1edcbd7fd3f678925afe6b518929a5b901
#   patched:  2601901e7c947fb6e8fba3a79a897d140e03fd3c0b9bbef6d4cfa48357a1b7c3

# Expected 31 bytes at 0x9fe1f00 in the unpatched binary. Guards against applying
# the patch to a different build at a coincidentally identical offset.
FINGERPRINT='55 48 89 e5 f0 ff 47 0c 48 8b 47 68 48 83 c7 28 48 85 c0 48 0f 45 f8 89 f0'

case "${1:-apply}" in
  apply)  FROM=$ORIG_BYTE;    TO=$PATCHED_BYTE; VERB="patched" ;;
  revert) FROM=$PATCHED_BYTE; TO=$ORIG_BYTE;    VERB="reverted" ;;
  *) echo "usage: $0 [apply|revert]" >&2; exit 2 ;;
esac

colima ssh -- sudo sh -c '
OFFSET='"$OFFSET"'; FROM='"$FROM"'; TO='"$TO"'; VERB="'"$VERB"'"
FINGERPRINT="'"$FINGERPRINT"'"
found=0; changed=0
for fs in '"$SNAPROOT"'/*/fs; do
  bin="$fs/'"$REL"'"
  [ -f "$bin" ] || continue
  found=$((found+1))

  ctx=$(dd if="$bin" bs=1 skip=$((OFFSET-25)) count=25 status=none | od -An -tx1 | tr -s " \n" " " | sed "s/^ //;s/ $//")
  if [ "$ctx" != "$FINGERPRINT" ]; then
    echo "SKIP  unrecognised code at this offset (different build?): $bin"
    echo "      expected: $FINGERPRINT"
    echo "      found:    $ctx"
    continue
  fi

  cur=$(dd if="$bin" bs=1 skip=$OFFSET count=1 status=none | od -An -tx1 | tr -d " ")
  if [ "$cur" = "$TO" ]; then
    echo "OK    already $VERB: $bin"
  elif [ "$cur" = "$FROM" ]; then
    tmp=$(dirname "$bin")/.dune-patch-tmp
    cp --preserve=all "$bin" "$tmp" || { echo "FAIL  copy failed: $bin"; continue; }
    printf "$(printf "\\\\%03o" $((0x$TO)))" | dd of="$tmp" bs=1 seek=$OFFSET count=1 conv=notrunc status=none
    # atomic swap: running processes keep the old inode and are left alone
    mv -f "$tmp" "$bin" && { echo "DONE  $VERB: $bin"; changed=$((changed+1)); }
  else
    echo "SKIP  unexpected byte 0x$cur (expected 0x$FROM or 0x$TO): $bin"
  fi
done

if [ "$found" = 0 ]; then
  echo "No server binary found in the containerd snapshots."
  echo "Is the image unpacked? Try: k3s crictl images | grep seabass-server"
  exit 1
fi
echo "---"
echo "$found layer(s) inspected, $changed changed."
[ "$changed" -gt 0 ] && echo "Now delete the Survival_1 pod so the operator recreates it with the new layer."
exit 0
'
