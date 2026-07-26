#!/usr/bin/env bash
#
# dune-teardown.sh — remove what dune-bootstrap.sh built.
#
#   ./dune-teardown.sh                 delete the VM and the network config,
#                                      keep the downloaded depot
#   ./dune-teardown.sh --arm-images    also delete the rewritten image tarballs
#   ./dune-teardown.sh --all           also delete the whole depot directory
#   ./dune-teardown.sh --keep-network  leave the pf configuration in place
#
# What this destroys, in plain terms: the colima VM, and with it k3s, every
# container image, and the world database — the database uses local-path
# storage, which means a directory inside the VM. There is no reattach path.
# Take a backup first if the world matters:
#
#   colima ssh -- bash ~/dune-depot/linux-depot/scripts/battlegroup.sh backup
#
# What it does not touch: the Steam depot (unless asked), your Funcom token,
# and anything in this repository.

set -euo pipefail

COLIMA_PROFILE="${COLIMA_PROFILE:-default}"
DEPOT_ROOT="${DUNE_DEPOT:-$HOME/dune-depot}"
STATE_DIR="${DUNE_STATE_DIR:-$HOME/.dune-bootstrap}"
PF_ANCHOR_NAME="dune"
PF_ANCHOR_FILE="/etc/pf.anchors/dune"
PF_CONF="/etc/pf.conf"

DELETE_ARM_IMAGES=0
DELETE_DEPOT=0
KEEP_NETWORK=0
ASSUME_YES=0
KEEP_VM=0

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_DIM=$'\033[2m'
else
    C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_DIM=""
fi

info() { printf '  %s\n' "$*"; }
ok()   { printf '  %s%s%s\n' "$C_GREEN" "$*" "$C_RESET"; }
skip() { printf '  %s%s%s\n' "$C_DIM" "$*" "$C_RESET"; }
warn() { printf '  %sWARN%s  %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '\n%sFAILED%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

usage() {
    cat <<EOF
dune-teardown.sh — remove the VM, the cluster and the network configuration

Options
  --arm-images     also delete the rewritten arm64 tarballs ($DEPOT_ROOT/arm-images)
  --all            also delete the entire depot ($DEPOT_ROOT)
  --keep-network   do not touch $PF_CONF / $PF_ANCHOR_FILE
  --keep-vm        leave the colima VM alone (network cleanup only)
  --profile NAME   colima profile (default: $COLIMA_PROFILE)
  --depot DIR      depot location (default: $DEPOT_ROOT)
  -y, --yes        do not ask
  -h, --help       this text
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --arm-images) DELETE_ARM_IMAGES=1; shift ;;
        --all) DELETE_ARM_IMAGES=1; DELETE_DEPOT=1; shift ;;
        --keep-depot) shift ;;            # the default; accepted for symmetry
        --keep-network) KEEP_NETWORK=1; shift ;;
        --keep-vm) KEEP_VM=1; shift ;;
        --profile) COLIMA_PROFILE="$2"; shift 2 ;;
        --depot) DEPOT_ROOT="$2"; shift 2 ;;
        -y|--yes) ASSUME_YES=1; shift ;;
        *) printf 'unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

vm_running() { colima status --profile "$COLIMA_PROFILE" >/dev/null 2>&1; }

# ------------------------------------------------------------------ inventory --

printf '\n%sTeardown%s  profile "%s"\n\n' "$C_BOLD" "$C_RESET" "$COLIMA_PROFILE"

BATTLEGROUP=""
if [ "$KEEP_VM" != "1" ] && vm_running; then
    BATTLEGROUP="$(colima ssh --profile "$COLIMA_PROFILE" -- sudo k3s kubectl get ns -o name </dev/null 2>/dev/null \
        | tr -d '\r' | sed 's|namespace/||' | grep '^funcom-seabass-' | sed 's/^funcom-seabass-//' | head -1 || true)"
fi

printf 'Will be deleted:\n'
if [ "$KEEP_VM" = "1" ]; then
    skip "the colima VM is kept (--keep-vm)"
else
    info "the colima VM \"$COLIMA_PROFILE\" — k3s, all container images, all cluster state"
    if [ -n "$BATTLEGROUP" ]; then
        printf '  %s%sthe world database of battlegroup %s — it lives on local-path storage%s\n' \
            "$C_BOLD" "$C_RED" "$BATTLEGROUP" "$C_RESET"
        printf '  %s%sinside the VM and cannot be recovered afterwards.%s\n' "$C_BOLD" "$C_RED" "$C_RESET"
        printf '\n  Back it up first if you want to keep it:\n'
        printf '    colima ssh -- bash %s/linux-depot/scripts/battlegroup.sh backup\n\n' "$DEPOT_ROOT"
    fi
fi
[ "$KEEP_NETWORK" = "1" ] && skip "pf configuration is kept (--keep-network)" \
                          || info "the pf anchor ($PF_ANCHOR_FILE) and its three lines in $PF_CONF"
[ "$DELETE_ARM_IMAGES" = "1" ] && info "$DEPOT_ROOT/arm-images ($(du -sh "$DEPOT_ROOT/arm-images" 2>/dev/null | awk '{print $1}' || echo '?'))"
[ "$DELETE_DEPOT" = "1" ] && info "$DEPOT_ROOT in full ($(du -sh "$DEPOT_ROOT" 2>/dev/null | awk '{print $1}' || echo '?'))"

printf '\nWill be kept:\n'
[ "$DELETE_DEPOT" = "1" ] || info "$DEPOT_ROOT — the Steam depot, so a rebuild does not download 4.5 GB again"
[ "$DELETE_ARM_IMAGES" = "1" ] || [ "$DELETE_DEPOT" = "1" ] || info "$DEPOT_ROOT/arm-images — the rewritten tarballs, so phase 3 is instant next time"
info "$STATE_DIR — the bootstrap logs"
info "this repository, and your self-hosting token wherever you keep it"

answer=""
if [ "$ASSUME_YES" != "1" ]; then
    { : >/dev/tty; } 2>/dev/null || die "no terminal to confirm on; pass --yes if you are sure"
    printf '\nType %syes%s to proceed: ' "$C_BOLD" "$C_RESET" > /dev/tty
    IFS= read -r answer < /dev/tty
    [ "$answer" = "yes" ] || { printf '\nAborted, nothing was changed.\n'; exit 0; }
fi

printf '\n'

# ------------------------------------------------------------------- network --
# Done before the VM goes away: reloading pf while an anchor file it references
# is missing is the one way to leave pf in a confusing state.

if [ "$KEEP_NETWORK" != "1" ]; then
    if sudo grep -q "\"$PF_ANCHOR_NAME\"" "$PF_CONF" 2>/dev/null; then
        info "removing the dune anchor from $PF_CONF (a backup is kept)"
        tmp="$(mktemp -t dune-pfconf)"
        sudo grep -v "^rdr-anchor \"$PF_ANCHOR_NAME\"$" "$PF_CONF" \
            | grep -v "^anchor \"$PF_ANCHOR_NAME\"$" \
            | grep -v "^load anchor \"$PF_ANCHOR_NAME\" from " > "$tmp"
        if sudo pfctl -n -f "$tmp" 2>/dev/null; then
            sudo cp "$PF_CONF" "$PF_CONF.dune-backup-$(date +%Y%m%d%H%M%S)"
            sudo cp "$tmp" "$PF_CONF"
            sudo pfctl -f "$PF_CONF" >/dev/null 2>&1 || warn "pfctl reload reported a problem"
            ok "pf.conf cleaned and reloaded"
        else
            warn "the cleaned pf.conf does not parse — leaving $PF_CONF untouched"
        fi
        rm -f "$tmp"
    else
        skip "$PF_CONF has no dune anchor"
    fi

    if sudo test -f "$PF_ANCHOR_FILE"; then
        sudo rm -f "$PF_ANCHOR_FILE"
        ok "removed $PF_ANCHOR_FILE"
    else
        skip "$PF_ANCHOR_FILE does not exist"
    fi
    # The DNAT rule and the return route live inside the VM and disappear with
    # it; there is nothing to clean up on that side.
fi

# ------------------------------------------------------------------------ VM --

if [ "$KEEP_VM" != "1" ]; then
    if vm_running || colima list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$COLIMA_PROFILE"; then
        info "deleting the colima VM (this takes a moment — the disk image is large)"
        colima delete --profile "$COLIMA_PROFILE" --force || die "colima delete failed"
        ok "VM deleted"
    else
        skip "no colima profile \"$COLIMA_PROFILE\" to delete"
    fi
fi

# --------------------------------------------------------------------- depot --

if [ "$DELETE_DEPOT" = "1" ]; then
    if [ -d "$DEPOT_ROOT" ]; then
        info "deleting $DEPOT_ROOT"
        rm -rf "$DEPOT_ROOT"
        ok "depot deleted"
    fi
elif [ "$DELETE_ARM_IMAGES" = "1" ]; then
    if [ -d "$DEPOT_ROOT/arm-images" ]; then
        info "deleting $DEPOT_ROOT/arm-images"
        rm -rf "$DEPOT_ROOT/arm-images"
        ok "rewritten tarballs deleted"
    fi
fi

cat <<EOF

${C_BOLD}Done.${C_RESET}
To build it again:  ./scripts/dune-bootstrap.sh
EOF
