#!/usr/bin/env bash
#
# dune-bootstrap.sh — from a bare Apple Silicon Mac to a running Dune: Awakening
# self-hosted world, in ten re-runnable phases.
#
#   ./dune-bootstrap.sh                 run every phase in order
#   ./dune-bootstrap.sh 6               run one phase (number or name)
#   ./dune-bootstrap.sh images k3s      run several, in the order given
#   ./dune-bootstrap.sh --from 7        run phase 7 to the end
#   ./dune-bootstrap.sh list            show the phases and exit
#
# Every phase inspects the live system first and skips itself when the work is
# already done, so an interrupted run is resumed by starting it again. Nothing
# is remembered in stamp files — the cluster itself is the source of truth.
#
# WHAT THIS SCRIPT DOES AND DOES NOT SHIP
# ---------------------------------------
# It downloads Funcom's Linux server depot from Steam with the user's own
# (anonymous) session, rewrites image metadata on the user's own disk, applies
# manifests that we wrote ourselves, and then hands the world creation over to
# Funcom's own scripts from that depot. It contains no Funcom YAML, no images,
# no virtual disk, and no patched binary. See README.md.
#
# WHAT IT NEEDS FROM YOU
# ----------------------
# Exactly one secret: the self-hosting token from account.duneawakening.com.
# It is read from a file (--token-file) or from a silent prompt, is passed to
# Funcom's world.sh over a pipe, and never appears in the process list, in the
# terminal, or in the log.
#
# LAYOUT ASSUMED
# --------------
#   <repo>/scripts/dune-bootstrap.sh   this file
#   <repo>/scripts/rearch.py           amd64 -> arm64 metadata rewrite
#   <repo>/scripts/dune-patch.sh       the one-byte Rosetta fix
#   <repo>/manifests/**.yaml           the operator manifests (phase 6)
#   ~/dune-depot/                      depot, tools and rebuilt image tarballs
#
# The depot has to live under $HOME because colima mounts $HOME into the VM and
# phase 8 runs Funcom's scripts from inside the VM against that path.

set -euo pipefail

# ---------------------------------------------------------------- constants --

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_PATH/.." && pwd)"

# Steam. App 4754530 is "Dune: Awakening Self-Hosted Server"; 4754532 is the
# Linux depot. 4754531 is the Windows depot (Hyper-V VHDX) and is never touched.
STEAM_APP_ID=4754530
STEAM_LINUX_DEPOT=4754532
DEPOTDOWNLOADER_VERSION="3.4.0"

# Verified-good versions. Both are overridable; both were measured on the
# reference system rather than guessed.
K3S_VERSION_DEFAULT="v1.36.2+k3s1"
CERT_MANAGER_VERSION_DEFAULT="v1.16.2"

FUNCOM_REGISTRY="registry.funcom.com/funcom/self-hosting"
POSTGRES_IMAGE_TAG="17.4-alpine-fc-13"      # as referenced by the world template
RABBITMQ_BASE_IMAGE="rabbitmq:3.13.7-management"
KUBE_RBAC_PROXY_IMAGE="quay.io/brancz/kube-rbac-proxy:v0.18.1"

OPERATOR_NAMESPACE="funcom-operators"
BATTLEGROUP_NS_PREFIX="funcom-seabass-"
GAME_PORT_LOW=7777
GAME_PORT_HIGH=7810
PF_ANCHOR_NAME="dune"
PF_ANCHOR_FILE="/etc/pf.anchors/dune"
PF_CONF="/etc/pf.conf"

# Hard floors. macOS 26 is not a preference: Rosetta for Linux gained AVX2 only
# there, and the server dies on SIGILL below it. 48 GB is the floor for a 32 GiB
# VM plus a usable host.
MIN_MACOS_MAJOR=26
MIN_RAM_GB=48
MIN_FREE_DISK_GB=80

# ------------------------------------------------------------------ defaults --

COLIMA_PROFILE="${COLIMA_PROFILE:-default}"
VM_CPUS="${DUNE_VM_CPUS:-8}"
VM_MEMORY_GB="${DUNE_VM_MEMORY:-32}"
# 60 GiB is enough but leaves only ~20 GiB headroom once the 4.5 GB server image
# is unpacked (it costs ~11 GiB unpacked, and containerd keeps old snapshots).
VM_DISK_GB="${DUNE_VM_DISK:-80}"
K3S_VERSION="${DUNE_K3S_VERSION:-$K3S_VERSION_DEFAULT}"
CERT_MANAGER_VERSION="${DUNE_CERT_MANAGER_VERSION:-$CERT_MANAGER_VERSION_DEFAULT}"

DEPOT_ROOT="${DUNE_DEPOT:-$HOME/dune-depot}"
MANIFEST_DIR="${DUNE_MANIFESTS:-$REPO_ROOT/manifests}"
STATE_DIR="${DUNE_STATE_DIR:-$HOME/.dune-bootstrap}"

WORLD_NAME="${DUNE_WORLD_NAME:-}"
WORLD_REGION="${DUNE_WORLD_REGION:-}"
TOKEN_FILE="${DUNE_TOKEN_FILE:-}"
# Funcom's template caps the Hagga Basin server at 12Gi. Because only a limit is
# given, Kubernetes derives the request from it — so the value has to fit the VM
# *and* the process, which idles around 11 GiB. "auto" sizes it from the VM.
SERVER_MEMORY="${DUNE_SERVER_MEMORY:-auto}"
LAN_IP_OVERRIDE="${DUNE_LAN_IP:-}"

ASSUME_YES=0
FORCE=0
VERBOSE=0
LOGGING=1

# --------------------------------------------------------------------- state --

LAN_IP=""            # the Mac's LAN address; becomes node-external-ip
LAN_IFACE=""         # the Mac interface that address sits on
VM_IP=""             # colima's reachable address (col0), pf redirect target
CURRENT_PHASE=""
TMP_DIR=""
LOG_FILE=""

# ------------------------------------------------------------------- output --

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

now() { date "+%H:%M:%S"; }
info() { printf '%s  %s\n' "$(now)" "$*"; }
ok()   { printf '%s  %s%s%s\n' "$(now)" "$C_GREEN" "$*" "$C_RESET"; }
skip() { printf '%s  %s%s%s\n' "$(now)" "$C_DIM" "$*" "$C_RESET"; }
warn() { printf '%s  %sWARN%s  %s\n' "$(now)" "$C_YELLOW" "$C_RESET" "$*" >&2; }

# Every failure says which phase it happened in and, where we can, what to do
# about it. A bare "command failed" in a 40-minute script is useless.
die() {
    printf '\n%s%sFAILED%s in phase %s%s%s\n' \
        "$C_BOLD" "$C_RED" "$C_RESET" "$C_BOLD" "${CURRENT_PHASE:-startup}" "$C_RESET" >&2
    printf '  %s\n' "$*" >&2
    if [ -n "$LOG_FILE" ]; then
        printf '  log: %s\n' "$LOG_FILE" >&2
    fi
    exit 1
}

banner() {
    printf '\n%s══ %s ══%s\n' "$C_BOLD$C_BLUE" "$*" "$C_RESET"
}

# Prompts and secret input bypass stdout on purpose: stdout is teed into the log
# and may be a pipe.
require_tty() {
    # Actually open it: /dev/tty exists even where it cannot be opened, and the
    # failure then arrives as an unreadable redirection error mid-prompt.
    { : >/dev/tty; } 2>/dev/null || die \
"this step needs a terminal to ask a question.
   Supply the answers as options instead (--world-name, --world-region, --token-file)."
}

ask() {   # ask "question" -> echoes the answer
    local q="$1" answer=""
    if [ "$ASSUME_YES" = "1" ]; then
        die "need input for \"$q\" but running with --yes; pass it as an option instead"
    fi
    require_tty
    printf '%s' "$q" > /dev/tty
    IFS= read -r answer < /dev/tty
    printf '%s' "$answer"
}

confirm() {  # confirm "question" -> 0 on yes
    local q="$1" answer=""
    [ "$ASSUME_YES" = "1" ] && return 0
    require_tty
    printf '%s [y/N]: ' "$q" > /dev/tty
    IFS= read -r answer < /dev/tty
    case "$answer" in [Yy]*) return 0 ;; *) return 1 ;; esac
}

# ------------------------------------------------------------------ plumbing --

have() { command -v "$1" >/dev/null 2>&1; }

trim() { printf '%s' "$1" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

# colima ssh with stdin attached (for `kubectl apply -f -` and friends).
vm() { colima ssh --profile "$COLIMA_PROFILE" -- "$@"; }

# colima ssh with stdin closed. Everything whose output we capture goes through
# this: with a terminal on stdin the ssh session gets a pty and the output comes
# back with carriage returns.
vmq() { colima ssh --profile "$COLIMA_PROFILE" -- "$@" </dev/null; }

# k3s ships its own kubectl/ctr/crictl. The VM also has a /usr/bin/ctr that
# talks to *docker's* containerd — using it would import images into the wrong
# daemon, which is a genuinely confusing way to lose an hour.
k()     { vmq sudo k3s kubectl "$@"; }
kin()   { vm  sudo k3s kubectl "$@"; }        # for `-f -` with stdin
kctr()  { vmq sudo k3s ctr -n k8s.io "$@"; }

kapply_file() {  # kapply_file <local path>
    [ -f "$1" ] || die "manifest not found: $1"
    # Server-side apply, because client-side apply stores a copy of the whole
    # manifest in the kubectl.kubernetes.io/last-applied-configuration annotation
    # and annotations are capped at 256 KiB. Funcom's battlegroups CRD alone is
    # 1 MB, so plain `kubectl apply` fails on it with "metadata.annotations: Too
    # long". (Funcom's own operator.sh sidesteps this with `kubectl replace`.)
    # Server-side apply keeps field ownership in managedFields instead, with no
    # size limit, and is what the Kubernetes project recommends for large CRDs.
    kin apply --server-side --force-conflicts -f - < "$1" \
        || die "kubectl apply failed for $1"
}

vm_write_file() {  # vm_write_file <path> [mode]  <<< content
    local path="$1" mode="${2:-0644}"
    vm sudo sh -c "cat > '$path' && chmod $mode '$path'"
}

vm_read_file() {   # prints nothing (rc 0) when the file is absent
    vmq sudo sh -c "cat '$1' 2>/dev/null || true"
}

vm_file_matches() {  # vm_file_matches <path> <desired content>
    local current
    current="$(vm_read_file "$1")"
    [ "$current" = "$2" ]
}

# Long operations print a heartbeat, because a silent terminal during a 4.5 GB
# image import is indistinguishable from a hang.
run_slow() {  # run_slow <label> <command...>
    local label="$1"; shift
    local start=$SECONDS pid rc=0
    # stdin is closed on purpose: these run inside `while read` loops that are
    # fed by a here-document, and a child reading stdin would eat the loop.
    "$@" </dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        sleep 15
        kill -0 "$pid" 2>/dev/null && info "  ${C_DIM}… $label — $((SECONDS - start))s${C_RESET}"
    done
    set +e; wait "$pid"; rc=$?; set -e
    return $rc
}

human_gb() { printf '%s' "$(( $1 / 1024 / 1024 / 1024 ))"; }

json_field() {  # json_field <json> <key>   — python3 is a hard requirement anyway
    python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get(sys.argv[2],""))' "$1" "$2" 2>/dev/null || true
}

cleanup() {
    local rc=$?
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
    # Best-effort: never leave a helper container behind from phase 7.
    if [ "${DOCKER_HELPER_RUNNING:-0}" = "1" ] && have docker; then
        docker rm -f dune-dbutils-patch >/dev/null 2>&1 || true
        docker rm -f dune-rmq-certs >/dev/null 2>&1 || true
    fi
    exit $rc
}
trap cleanup EXIT
trap 'die "interrupted"' INT TERM

# ================================================================= phase 0 ===
# Preflight. Everything here is a hard fact about the machine that cannot be
# worked around later, so it fails loudly and says what to do.

phase_preflight() {
    banner "0 · preflight"

    [ "$(uname -s)" = "Darwin" ] || die "this script only runs on macOS"

    local arch; arch="$(uname -m)"
    [ "$arch" = "arm64" ] || die \
"Apple Silicon required (found $arch).
   Rosetta for Linux is the whole mechanism here; there is no Intel path."

    local macos_ver macos_major
    macos_ver="$(sw_vers -productVersion)"
    macos_major="${macos_ver%%.*}"
    if [ "$macos_major" -lt "$MIN_MACOS_MAJOR" ]; then
        die \
"macOS $MIN_MACOS_MAJOR or newer required (found $macos_ver).
   Rosetta *for Linux* — a different translator from Rosetta 2 — only gained
   AVX2 in macOS 26. On older releases the game server dies with SIGILL before
   anything else matters. This is a hard floor, not a recommendation."
    fi
    ok "macOS $macos_ver on $arch"

    local ram_bytes ram_gb
    ram_bytes="$(sysctl -n hw.memsize)"
    ram_gb="$(human_gb "$ram_bytes")"
    if [ "$ram_gb" -lt "$MIN_RAM_GB" ]; then
        die \
"$MIN_RAM_GB GB of RAM required (found ${ram_gb} GB).
   Hagga Basin alone idles around 11 GiB and the battlegroup holds ~14 GiB warm.
   RAM, not CPU, is the binding constraint for this workload."
    fi
    if [ "$(( VM_MEMORY_GB + 12 ))" -gt "$ram_gb" ]; then
        warn "VM asks for ${VM_MEMORY_GB} GiB of ${ram_gb} GB total — leaves little for macOS."
    fi
    ok "RAM ${ram_gb} GB (VM will take ${VM_MEMORY_GB} GiB)"

    local free_kb free_gb
    free_kb="$(df -k /System/Volumes/Data | awk 'NR==2 {print $4}')"
    free_gb="$(( free_kb / 1024 / 1024 ))"
    if [ "$free_gb" -lt "$MIN_FREE_DISK_GB" ]; then
        die \
"${MIN_FREE_DISK_GB} GB of free disk required (found ${free_gb} GB).
   Roughly: 5 GB depot + 13 GB rewritten image tarballs + a VM disk that grows
   towards ${VM_DISK_GB} GB."
    fi
    ok "free disk ${free_gb} GB"

    local missing=""
    for cmd in colima docker curl unzip tar awk sed python3; do
        have "$cmd" || missing="$missing $cmd"
    done
    [ -z "$missing" ] || die \
"missing required commands:$missing
   colima:  brew install colima
   docker:  brew install docker      (the CLI is enough, colima runs the daemon)
   python3: xcode-select --install"

    python3 -c 'import sys; sys.exit(0)' >/dev/null 2>&1 || die \
"python3 is present but not usable (Command Line Tools stub?).
   Run: xcode-select --install"
    ok "colima $(colima version 2>/dev/null | head -1 | awk '{print $3}'), docker CLI, python3"

    have zig || warn \
"zig not found — only needed for scripts/avx-test and scripts/atomics-test.
   The bootstrap itself does not need it. (brew install zig)"

    [ -d /Library/Apple/usr/libexec/oah/RosettaLinux ] || die \
"Rosetta for Linux is not installed.
   Run: softwareupdate --install-rosetta --agree-to-license"
    ok "Rosetta for Linux present"

    # The repo pieces the later phases call into.
    [ -f "$SCRIPT_PATH/rearch.py" ]    || die "missing $SCRIPT_PATH/rearch.py"
    [ -f "$SCRIPT_PATH/dune-patch.sh" ] || die "missing $SCRIPT_PATH/dune-patch.sh"
    if [ ! -d "$MANIFEST_DIR" ]; then
        warn "manifest directory $MANIFEST_DIR does not exist yet — phase 6 will need it"
    else
        local nman
        nman="$(find "$MANIFEST_DIR" -name '*.yaml' -type f 2>/dev/null | wc -l | tr -d ' ')"
        ok "manifests: $nman file(s) in $MANIFEST_DIR"
    fi

    # The depot has to be inside $HOME: colima mounts $HOME into the VM, and
    # phase 8 executes Funcom's world.sh from that path *inside* the VM.
    case "$DEPOT_ROOT" in
        "$HOME"/*) : ;;
        *) die \
"the depot must live under \$HOME (currently $DEPOT_ROOT).
   colima only mounts \$HOME into the VM, and phase 8 runs Funcom's scripts
   from inside the VM. Use --depot ~/somewhere." ;;
    esac
    mkdir -p "$DEPOT_ROOT" "$DEPOT_ROOT/tools" "$DEPOT_ROOT/arm-images" "$DEPOT_ROOT/.tmp"

    detect_lan_ip
    ok "LAN address $LAN_IP on $LAN_IFACE (this becomes node-external-ip)"

    # Phase 9 is the only phase that needs root on the Mac itself (everything else
    # sudo-es inside the VM, where it is passwordless). Say so now rather than
    # after the forty minutes it takes to get there.
    if ! sudo -n true 2>/dev/null; then
        if [ -t 0 ] || { : >/dev/tty; } 2>/dev/null; then
            info "  phase 9 edits $PF_CONF and will ask for your macOS password."
        else
            warn "phase 9 needs root on this Mac to write $PF_CONF, and there is no"
            warn "terminal to ask for the password on. It will fail at the very end."
            warn "Either run this from a terminal, or afterwards run just that phase:"
            warn "    ./scripts/dune-bootstrap.sh network"
        fi
    fi
}

detect_lan_ip() {
    if [ -n "$LAN_IP_OVERRIDE" ]; then
        LAN_IP="$LAN_IP_OVERRIDE"
        LAN_IFACE="$(route -n get "$LAN_IP" 2>/dev/null | awk '/interface:/{print $2}')"
        [ -n "$LAN_IFACE" ] || LAN_IFACE="en0"
        return
    fi
    LAN_IFACE="$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')"
    [ -n "$LAN_IFACE" ] || die "no default route — is this Mac on a network?"
    LAN_IP="$(ipconfig getifaddr "$LAN_IFACE" 2>/dev/null || true)"
    [ -n "$LAN_IP" ] || die \
"could not read an IPv4 address from $LAN_IFACE.
   Pass it explicitly with --lan-ip if you know it."
    case "$LAN_IP" in
        169.254.*) die "$LAN_IFACE only has a link-local address ($LAN_IP)" ;;
    esac
}

# ================================================================= phase 1 ===
# The VM. colima brings the Linux guest, Rosetta and k3s in one step; k3s is
# configured in phase 4 and the images are placed in phase 3.

phase_vm_done() {
    colima status --profile "$COLIMA_PROFILE" >/dev/null 2>&1 || return 1
    vmq true >/dev/null 2>&1 || return 1
    return 0
}

phase_vm() {
    banner "1 · virtual machine"

    if phase_vm_done && [ "$FORCE" != "1" ]; then
        skip "colima profile '$COLIMA_PROFILE' is already running"
    else
        info "starting colima (vz + Rosetta, ${VM_CPUS} CPUs, ${VM_MEMORY_GB} GiB, ${VM_DISK_GB} GiB disk)"
        info "  first start downloads an Ubuntu image — several minutes"
        # Deliberately WITHOUT --kubernetes. colima's built-in k3s runs with
        # --docker, i.e. it uses Docker's containerd rather than its own. We need
        # k3s's own containerd for two reasons: the auto-import directory
        # /var/lib/rancher/k3s/agent/images (how the rewritten arm64 tarballs get
        # in) and the overlayfs snapshot layout (where the one-byte server patch
        # is applied). With --docker neither exists.
        colima start --profile "$COLIMA_PROFILE" \
            --vm-type=vz --vz-rosetta \
            --cpus "$VM_CPUS" --memory "$VM_MEMORY_GB" --disk "$VM_DISK_GB" \
            --network-address \
            || die "colima start failed — see the output above"
    fi

    # k3s, installed by us inside the guest so that it brings its own containerd.
    if vmq sh -c 'command -v k3s >/dev/null 2>&1' && \
       vmq sh -c 'sudo systemctl is-active --quiet k3s' && [ "$FORCE" != "1" ]; then
        skip "k3s already installed and running in the VM"
    else
        info "installing k3s ${K3S_VERSION} in the VM (its own containerd, not Docker's)"
        vmq sh -c "curl -sfL https://get.k3s.io | \
            INSTALL_K3S_VERSION='${K3S_VERSION}' \
            INSTALL_K3S_EXEC='server --disable=traefik --disable=servicelb --write-kubeconfig-mode 644' \
            sh -s -" >/dev/null 2>&1 \
            || die "k3s installation failed. Does the VM have working DNS and internet access?
   Check with: colima ssh -- curl -sI https://get.k3s.io"

        info "  waiting for the k3s API to answer"
        local waited=0
        until vmq sh -c 'sudo k3s kubectl get --raw /readyz' >/dev/null 2>&1; do
            waited=$((waited + 3)); sleep 3
            [ "$waited" -lt 180 ] || die "k3s did not become ready within 180s.
   Look at: colima ssh -- sudo journalctl -u k3s -n 50"
        done
        ok "k3s running"
    fi

    # The whole image and patch strategy depends on this socket existing.
    vmq sh -c 'sudo test -S /run/k3s/containerd/containerd.sock' || die \
"k3s is running but has no containerd socket of its own at
   /run/k3s/containerd/containerd.sock — it was probably started with --docker.
   That breaks both the arm64 image import and the one-byte patch.
   Tear down and let this script create the VM: ./scripts/dune-teardown.sh"

    # Rosetta has to be registered as a binfmt handler inside the guest; without
    # it every amd64 image fails with "exec format error".
    local binfmt
    binfmt="$(vmq sh -c 'cat /proc/sys/fs/binfmt_misc/rosetta 2>/dev/null | head -1 || true')"
    binfmt="$(trim "$binfmt")"
    [ "$binfmt" = "enabled" ] || die \
"Rosetta is not registered inside the VM (/proc/sys/fs/binfmt_misc/rosetta says '${binfmt:-nothing}').
   The VM was probably created without --vz-rosetta. Tear it down and retry:
     ./scripts/dune-teardown.sh --keep-depot"
    ok "Rosetta binfmt handler active in the guest"

    local status_json
    status_json="$(colima status --profile "$COLIMA_PROFILE" --json 2>/dev/null || true)"
    VM_IP="$(json_field "$status_json" ip_address)"
    [ -n "$VM_IP" ] || die \
"the VM has no reachable IP address.
   It must be started with --network-address, otherwise the Mac cannot forward
   game traffic into it. Tear down and retry."
    # Note: colima reports kubernetes=true in its status once any k3s is running,
    # including the one we installed ourselves. So that flag says nothing about
    # which containerd is in use — the socket check above is the real test.

    ok "VM at $VM_IP"

    # Report the real geometry; colima silently keeps the old disk size when a
    # profile is reused, and a too-small disk only bites during the image import.
    local vm_mem vm_disk vm_cpu
    vm_mem="$(json_field "$status_json" memory)"
    vm_disk="$(json_field "$status_json" disk)"
    vm_cpu="$(json_field "$status_json" cpu)"
    if [ -n "$vm_mem" ] && [ -n "$vm_disk" ]; then
        info "  VM geometry: ${vm_cpu} CPUs, $(human_gb "$vm_mem") GiB RAM, $(human_gb "$vm_disk") GiB disk"
        if [ "$(human_gb "$vm_disk")" -lt 60 ]; then
            warn "VM disk is under 60 GiB — the server image needs ~11 GiB unpacked on top of a 4.5 GB tarball"
        fi
    fi
}

# ================================================================= phase 2 ===
# The depot. Anonymous Steam download of the Linux depot only. The Windows depot
# (4754531) holds nothing but a Hyper-V VHDX and is deliberately never fetched.

depot_complete() {
    [ -f "$DEPOT_ROOT/linux-depot/images/battlegroup/version.txt" ] || return 1
    [ -f "$DEPOT_ROOT/linux-depot/images/operators/version.txt" ] || return 1
    [ -f "$DEPOT_ROOT/linux-depot/scripts/setup/world.sh" ] || return 1
    [ -f "$DEPOT_ROOT/linux-depot/scripts/setup/templates/world-template.yaml" ] || return 1
    local server_tar size crds
    server_tar="$DEPOT_ROOT/linux-depot/images/battlegroup/server.tar"
    [ -f "$server_tar" ] || return 1
    size="$(stat -f%z "$server_tar")"
    [ "$size" -gt 4000000000 ] || return 1
    crds="$(ls -1 "$DEPOT_ROOT/linux-depot/images/operators/crds/"*.yaml 2>/dev/null | wc -l | tr -d ' ')"
    [ "$crds" -ge 26 ] || return 1
    return 0
}

phase_depot() {
    banner "2 · Steam depot"

    local dd="$DEPOT_ROOT/tools/DepotDownloader"
    if [ ! -x "$dd" ]; then
        info "fetching DepotDownloader $DEPOTDOWNLOADER_VERSION (arm64 native, replaces SteamCMD)"
        local url zip
        url="https://github.com/SteamRE/DepotDownloader/releases/download/DepotDownloader_${DEPOTDOWNLOADER_VERSION}/DepotDownloader-macos-arm64.zip"
        zip="$DEPOT_ROOT/tools/depotdownloader.zip"
        curl -fsSL -o "$zip" "$url" || die "download failed: $url"
        unzip -o -q "$zip" -d "$DEPOT_ROOT/tools" || die "could not unpack $zip"
        rm -f "$zip"
        chmod +x "$dd"
        xattr -d com.apple.quarantine "$dd" 2>/dev/null || true
        ok "DepotDownloader installed"
    else
        skip "DepotDownloader already present"
    fi

    if depot_complete && [ "$FORCE" != "1" ]; then
        skip "Linux depot already downloaded ($(du -sh "$DEPOT_ROOT/linux-depot" | awk '{print $1}'))"
        return
    fi

    info "downloading Steam depot $STEAM_LINUX_DEPOT (~4.5 GB, anonymous — no credentials)"
    ( cd "$DEPOT_ROOT" && "$dd" \
        -app "$STEAM_APP_ID" -depot "$STEAM_LINUX_DEPOT" \
        -os linux -osarch 64 \
        -dir "$DEPOT_ROOT/linux-depot" ) || die \
"DepotDownloader failed.
   The depot is free to download anonymously; a failure here is usually network
   or a Steam-side outage. Re-running resumes where it stopped."

    depot_complete || die \
"the depot looks incomplete after download.
   Expected images/battlegroup/server.tar (>4 GB), the 26 CRDs and
   scripts/setup/world.sh under $DEPOT_ROOT/linux-depot."
    ok "depot complete — build $(cat "$DEPOT_ROOT/linux-depot/images/battlegroup/version.txt")"
}

# ================================================================= phase 3 ===
# Images. containerd's CRI layer hides images whose architecture does not match
# the node, so `ctr images import` succeeds and kubelet still tries to pull.
# rearch.py flips the metadata to arm64; the payload stays amd64 and Rosetta
# runs it. Nothing is translated, repacked or modified inside the layers.

bg_version() { cat "$DEPOT_ROOT/linux-depot/images/battlegroup/version.txt" | tr -d '\r\n'; }
op_version() { cat "$DEPOT_ROOT/linux-depot/images/operators/version.txt" | tr -d '\r\n'; }

# source tarball | rewritten tarball | image reference it carries
#
# Two of Funcom's images are not in this list in their original form:
#   * server-rabbitmq — phase 7 builds a native arm64 replacement under the same
#     tag, because Erlang's JIT does not survive translation.
#   * db-utils — it is imported here so the set is complete even if phase 7 is
#     skipped, and phase 7 then replaces it with the patched build, same tag.
image_table() {
    local bg op d
    bg="$(bg_version)"; op="$(op_version)"; d="$DEPOT_ROOT/linux-depot/images"
    cat <<EOF
$d/battlegroup/server.tar|server-arm64.tar|$FUNCOM_REGISTRY/seabass-server:$bg
$d/battlegroup/server-bg-director.tar|server-bg-director-arm64.tar|$FUNCOM_REGISTRY/seabass-server-bg-director:$bg
$d/battlegroup/server-text-router.tar|server-text-router-arm64.tar|$FUNCOM_REGISTRY/seabass-server-text-router:$bg
$d/battlegroup/server-gateway.tar|server-gateway-arm64.tar|$FUNCOM_REGISTRY/seabass-server-gateway:$bg
$d/battlegroup/server-db-utils.tar|server-db-utils-arm64.tar|$FUNCOM_REGISTRY/seabass-server-db-utils:$bg
$d/prerequisites/igw-postgres.tar|igw-postgres-arm64.tar|$FUNCOM_REGISTRY/igw-postgres:$POSTGRES_IMAGE_TAG
$d/operators/battlegroup-operator.tar|battlegroup-operator-arm64.tar|$FUNCOM_REGISTRY/igw-k8s-battlegroup-operator:$op
$d/operators/database-operator.tar|database-operator-arm64.tar|$FUNCOM_REGISTRY/igw-k8s-database-operator:$op
$d/operators/server-operator.tar|server-operator-arm64.tar|$FUNCOM_REGISTRY/igw-k8s-server-operator:$op
$d/operators/utilities-operator.tar|utilities-operator-arm64.tar|$FUNCOM_REGISTRY/igw-k8s-utilities-operator:$op
EOF
}

rearch_one() {  # rearch_one <src> <dst>
    local src="$1" dst="$2"
    TMPDIR="$DEPOT_ROOT/.tmp" python3 "$SCRIPT_PATH/rearch.py" "$src" "$dst.partial" \
        || { rm -f "$dst.partial"; return 1; }
    mv -f "$dst.partial" "$dst"
}

K3S_IMAGE_DIR="/var/lib/rancher/k3s/agent/images"

push_tarball_to_vm() {  # push_tarball_to_vm <local tarball>
    local src="$1" base target local_size vm_size
    base="$(basename "$src")"
    target="$K3S_IMAGE_DIR/$base"
    local_size="$(stat -f%z "$src")"
    vm_size="$(trim "$(vmq sudo sh -c "stat -c%s '$target' 2>/dev/null || echo 0")")"
    if [ "$vm_size" = "$local_size" ]; then
        return 0
    fi
    # $HOME is mounted into the VM, so this is a guest-local copy — no transfer
    # over the ssh channel, which matters for a 4.5 GB file.
    vmq sudo sh -c "mkdir -p '$K3S_IMAGE_DIR' && cp '$src' '$target.partial' && mv -f '$target.partial' '$target'" \
        || return 1
    vm_size="$(trim "$(vmq sudo sh -c "stat -c%s '$target' 2>/dev/null || echo 0")")"
    [ "$vm_size" = "$local_size" ] || return 1
    return 0
}

image_in_containerd() {  # image_in_containerd <ref>
    kctr images ls -q 2>/dev/null | tr -d '\r' | grep -Fxq "$1"
}

import_tarball() {  # import_tarball <basename in K3S_IMAGE_DIR>
    vmq sudo k3s ctr -n k8s.io images import "$K3S_IMAGE_DIR/$1"
}

phase_images() {
    banner "3 · image preparation (amd64 → arm64 metadata)"

    depot_complete || die "phase 2 has not completed — no depot to work from"
    phase_vm_done || die "the VM is not running — run phase 1 first"

    local src base dst ref
    while IFS='|' read -r src base ref; do
        [ -n "$src" ] || continue
        dst="$DEPOT_ROOT/arm-images/$base"
        [ -f "$src" ] || die "depot file missing: $src"

        if [ -f "$dst" ] && [ "$dst" -nt "$src" ] && [ "$FORCE" != "1" ]; then
            skip "$base — already rewritten"
        else
            info "rewriting $(basename "$src") → $base ($(du -h "$src" | awk '{print $1}'))"
            run_slow "$base" rearch_one "$src" "$dst" || die \
"rearch failed for $src (see the Python error above).
   Two likely causes: no space left in $DEPOT_ROOT/.tmp — the server image
   needs roughly twice its 4.5 GB while it is being rewritten — or an archive
   that is not in OCI layout (no index.json)."
        fi

        info "  placing $base in the k3s image directory"
        run_slow "copy $base" push_tarball_to_vm "$dst" \
            || die "could not copy $dst into the VM (disk full?)"

        if image_in_containerd "$ref" && [ "$FORCE" != "1" ]; then
            skip "  $ref already in containerd"
        else
            info "  importing $ref"
            run_slow "import $base" import_tarball "$base" \
                || die "containerd import failed for $base"
        fi
    done <<EOF
$(image_table)
EOF

    ok "all Funcom images available to k3s as arm64"
    info "  note: cert-manager, kube-rbac-proxy, pghero, filebrowser and the"
    info "  postgres-exporter are pulled natively for arm64 from their upstreams."
}

# ================================================================= phase 4 ===
# k3s configuration. Two files, both of which live only in the VM and are lost
# with it. The scheduler profile is the subtle one: the world CR asks for
# `memory-focused-scheduler` by name, and without that profile the two pods that
# actually matter stay Pending with no useful event, while everything else looks
# perfectly healthy.

k3s_config_yaml() {
    # The address the apiserver advertises has to be one the VM actually owns.
    # Derive it the same way the kernel picks a source address for outbound
    # traffic, and fall back to whatever colima reported.
    local node_ip
    node_ip="$(vmq sh -c \
        "ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if(\$i==\"src\"){print \$(i+1); exit}}'" \
        2>/dev/null | tr -d ' \r\n')"
    [ -n "$node_ip" ] || node_ip="$VM_IP"

    cat <<EOF
# Written by dune-bootstrap.sh — do not hand-edit, it is regenerated.
#
# node-external-ip is what ends up in dune.farm_state.game_addr, i.e. the
# address the game client is told to connect to. It must be the Mac's LAN
# address, not the VM's.
node-external-ip: $LAN_IP
# ...but that address must NOT also be the one the apiserver advertises inside
# the cluster: the VM does not own it, so default/kubernetes would point at an
# unreachable endpoint. Every pod that talks to the API then dies in
# CrashLoopBackOff after a VM restart — the four Funcom operators,
# cert-manager-cainjector, local-path-provisioner, metrics-server — while the
# game's own pods keep running, which makes it look like cluster corruption.
# Measured 30.07.2026: endpoint was 192.168.0.67:6443 and every pod reported
# "dial tcp 10.43.0.1:443: i/o timeout". Pinning both to the VM's own address
# fixes it. NOTE: an already-broken cluster also needs the stale endpoint
# object removed once — k3s adds the new address but keeps the old one:
#   kubectl delete endpoints kubernetes -n default
#   kubectl delete endpointslice -n default -l kubernetes.io/service-name=kubernetes
advertise-address: $node_ip
node-ip: $node_ip
# kine, k3s' SQLite-Schicht, benutzt standardmässig _synchronous=NORMAL. In dem
# Modus darf SQLite einen bereits bestätigten Commit nach einem harten Stopp
# ZURÜCKROLLEN — ohne Korruption, aber mit Datenverlust. Das erklärt die alten
# Schäden "Namespaces/CRDs weg, Datei aber heil". FULL fsynct jeden Commit, damit
# übersteht der Datastore auch abruptes Ausschalten der VM (macOS-Update,
# Stromausfall, colima stop --force). Preis: mehr fsync-Last, auf NVMe irrelevant.
# NEBENWIRKUNG: ein gesetztes datastore-endpoint verhindert die automatische
# Migration von SQLite auf embedded etcd.
datastore-endpoint: "sqlite:///var/lib/rancher/k3s/server/db/state.db?_journal_mode=WAL&_synchronous=FULL&_busy_timeout=30000&_txlock=immediate"
kube-scheduler-arg:
- config=/etc/rancher/k3s/scheduler.yaml
# Deliberately aggressive: on a small VM disk the defaults start evicting pods
# and garbage-collecting images that took twenty minutes to import.
kubelet-arg:
- "eviction-hard=memory.available<100Mi,nodefs.available<1%,nodefs.inodesFree<1%,imagefs.available<1%,imagefs.inodesFree<1%"
- image-gc-high-threshold=99
- image-gc-low-threshold=98
- container-log-max-size=50Mi
- container-log-max-files=2
EOF
}

k3s_scheduler_yaml() {
    # The repository carries this file (manifests/scheduler-config.yaml) with
    # its reasoning attached; it is component config, not an API object, so it
    # is copied into the VM rather than applied. Use it when it is there, so
    # there is exactly one copy of the profile definition.
    if [ -f "$MANIFEST_DIR/scheduler-config.yaml" ]; then
        cat "$MANIFEST_DIR/scheduler-config.yaml"
        return
    fi
    cat <<'EOF'
# Written by dune-bootstrap.sh — do not hand-edit, it is regenerated.
#
# The second profile exists only because the world CR names it. Its scoring
# preference (NodeResourcesFit, weight 2) is irrelevant on a single node; what
# matters is that a scheduler answers to that name at all.
apiVersion: kubescheduler.config.k8s.io/v1
kind: KubeSchedulerConfiguration
clientConnection:
  kubeconfig: /var/lib/rancher/k3s/server/cred/scheduler.kubeconfig
profiles:
  - schedulerName: default-scheduler
  - schedulerName: memory-focused-scheduler
    plugins:
      score:
        enabled:
        - name: NodeResourcesFit
          weight: 2
EOF
}

wait_for_node_ready() {
    local timeout="${1:-300}" start=$SECONDS out
    while [ $((SECONDS - start)) -lt "$timeout" ]; do
        out="$(k get nodes --no-headers 2>/dev/null | awk '{print $2}' | tr -d '\r' || true)"
        case "$out" in
            Ready*) return 0 ;;
        esac
        sleep 5
        info "  ${C_DIM}… waiting for the node — $((SECONDS - start))s${C_RESET}"
    done
    return 1
}

# Ein systemd-Dienst, der beim Herunterfahren der VM die SQLite-WAL des
# k3s-Datastores eincheckt. "systemctl stop k3s" tut das NICHT (gemessen
# 30.07.2026: die WAL blieb byte-genau bei 18 MB), und k3s' Unit hat
# KillMode=process ohne TimeoutStopSec. Zusammen mit _synchronous=FULL in der
# config.yaml braucht es damit KEINE Disziplin des Nutzers mehr: ein geordneter
# Stopp checkpointet automatisch, ein harter Stopp kann nichts mehr verlieren.
install_checkpoint_unit() {
    local script unit
    script='#!/bin/sh
DB=/var/lib/rancher/k3s/server/db/state.db
[ -f "$DB" ] || exit 0
systemctl is-active --quiet k3s && systemctl stop k3s
python3 -c "
import sqlite3, sys, os
p = sys.argv[1]
try:
    c = sqlite3.connect(p, timeout=30)
    r = c.execute(\"PRAGMA wal_checkpoint(TRUNCATE);\").fetchone()
    c.close()
    w = p + \"-wal\"
    print(\"checkpoint\", r, \"wal:\", os.path.getsize(w) if os.path.exists(w) else 0)
except Exception as e:
    print(\"FEHLER:\", e)
" "$DB" 2>&1 | logger -t dune-checkpoint
sync
exit 0'
    unit='[Unit]
Description=Checkpoint k3s SQLite datastore before shutdown
DefaultDependencies=no
After=k3s.service
Requires=local-fs.target
Before=shutdown.target umount.target final.target
RequiresMountsFor=/var/lib/rancher

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=/usr/local/bin/dune-k3s-checkpoint

[Install]
WantedBy=multi-user.target'

    if vm_file_matches /usr/local/bin/dune-k3s-checkpoint "$script" \
       && vm_file_matches /etc/systemd/system/dune-k3s-checkpoint.service "$unit"; then
        skip "shutdown checkpoint unit unchanged"
        return 0
    fi
    info "installing the shutdown checkpoint unit (protects the datastore)"
    printf '%s\n' "$script" | vm_write_file /usr/local/bin/dune-k3s-checkpoint 0755 \
        || die "could not write /usr/local/bin/dune-k3s-checkpoint"
    printf '%s\n' "$unit" | vm_write_file /etc/systemd/system/dune-k3s-checkpoint.service 0644 \
        || die "could not write the checkpoint unit"
    vmq sudo systemctl daemon-reload || die "systemctl daemon-reload failed"
    vmq sudo systemctl enable --now dune-k3s-checkpoint.service >/dev/null 2>&1 \
        || warn "could not enable dune-k3s-checkpoint.service"
    ok "shutdown checkpoint unit active"
}

phase_k3s() {
    banner "4 · k3s configuration"

    phase_vm_done || die "the VM is not running — run phase 1 first"
    [ -n "$LAN_IP" ] || detect_lan_ip

    local want_conf want_sched changed=0
    want_conf="$(k3s_config_yaml)"
    want_sched="$(k3s_scheduler_yaml)"

    if vm_file_matches /etc/rancher/k3s/scheduler.yaml "$want_sched"; then
        skip "scheduler.yaml unchanged"
    else
        info "writing /etc/rancher/k3s/scheduler.yaml (memory-focused-scheduler profile)"
        printf '%s\n' "$want_sched" | vm_write_file /etc/rancher/k3s/scheduler.yaml 0644 \
            || die "could not write /etc/rancher/k3s/scheduler.yaml in the VM"
        changed=1
    fi

    if vm_file_matches /etc/rancher/k3s/config.yaml "$want_conf"; then
        skip "config.yaml unchanged (node-external-ip $LAN_IP)"
    else
        info "writing /etc/rancher/k3s/config.yaml (node-external-ip $LAN_IP)"
        printf '%s\n' "$want_conf" | vm_write_file /etc/rancher/k3s/config.yaml 0644 \
            || die "could not write /etc/rancher/k3s/config.yaml in the VM"
        changed=1
    fi

    install_checkpoint_unit

    local ext_ip
    ext_ip="$(trim "$(k get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}' 2>/dev/null || true)")"

    if [ "$changed" = "1" ] || [ "$ext_ip" != "$LAN_IP" ] || [ "$FORCE" = "1" ]; then
        info "restarting k3s to pick up the configuration"
        vmq sudo systemctl restart k3s || die "systemctl restart k3s failed"
        wait_for_node_ready 300 || die \
"the node did not become Ready within 5 minutes.
   Look at:  colima ssh -- sudo journalctl -u k3s -n 200 --no-pager"
    else
        wait_for_node_ready 120 || die "the node is not Ready"
    fi

    vmq sudo systemctl enable k3s >/dev/null 2>&1 || true

    # A Ready node does not yet mean the node object carries the external address:
    # kubelet re-registers it a few seconds after the restart. Checking straight
    # away reports 'none' on a setup that is in fact perfectly fine.
    local ext_waited=0
    while : ; do
        ext_ip="$(trim "$(k get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalIP")].address}' 2>/dev/null || true)")"
        [ "$ext_ip" = "$LAN_IP" ] && break
        ext_waited=$((ext_waited + 3))
        [ "$ext_waited" -lt 60 ] || die \
"the node reports external IP '${ext_ip:-none}' but the Mac is $LAN_IP, and it did
   not correct itself within 60s. Clients would be handed an address they cannot
   reach. Check node-external-ip in /etc/rancher/k3s/config.yaml and the k3s log:
     colima ssh -- sudo journalctl -u k3s -n 50"
        sleep 3
    done
    ok "node advertises $ext_ip to clients"

    # A scheduler profile that fails to parse takes the whole scheduler down, so
    # a Ready node is already most of the proof. Check the file is referenced.
    vmq sudo grep -q 'scheduler.yaml' /etc/rancher/k3s/config.yaml \
        || die "config.yaml lost its kube-scheduler-arg"

    ok "k3s ready — node external IP $ext_ip, memory-focused-scheduler configured"
}

# ================================================================= phase 5 ===
# Prerequisites. local-path and metrics-server ship with k3s; cert-manager is
# plain upstream Jetstack and is the only thing that has to be fetched. It is
# needed solely to issue the four operator webhook certificates and to inject
# their CA bundles.

deployment_available() {  # deployment_available <ns> <name>
    local out
    out="$(k get -n "$1" deployment "$2" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
    out="$(trim "$out")"
    [ -n "$out" ] && [ "$out" != "0" ]
}

phase_prereqs() {
    banner "5 · cluster prerequisites"

    wait_for_node_ready 120 || die "the node is not Ready — run phase 4"

    local d
    for d in local-path-provisioner metrics-server coredns; do
        if deployment_available kube-system "$d"; then
            ok "$d ready"
        else
            info "waiting for k3s built-in $d"
            k wait --for=condition=Available "deployment/$d" -n kube-system --timeout=180s >/dev/null 2>&1 \
                || warn "$d is not Available — continuing, but check it later"
        fi
    done

    if deployment_available cert-manager cert-manager \
       && deployment_available cert-manager cert-manager-webhook \
       && deployment_available cert-manager cert-manager-cainjector \
       && [ "$FORCE" != "1" ]; then
        skip "cert-manager already running"
        return
    fi

    local cache manifest_url
    cache="$DEPOT_ROOT/cache"
    mkdir -p "$cache"
    manifest_url="https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml"
    if [ ! -s "$cache/cert-manager-${CERT_MANAGER_VERSION}.yaml" ]; then
        info "fetching cert-manager ${CERT_MANAGER_VERSION} (upstream Jetstack release manifest)"
        curl -fsSL -o "$cache/cert-manager-${CERT_MANAGER_VERSION}.yaml" "$manifest_url" \
            || die "could not download $manifest_url"
    fi

    info "applying cert-manager ${CERT_MANAGER_VERSION}"
    kapply_file "$cache/cert-manager-${CERT_MANAGER_VERSION}.yaml"

    info "waiting for the three cert-manager deployments"
    k wait --for=condition=Available deployment --all -n cert-manager --timeout=300s >/dev/null 2>&1 \
        || die \
"cert-manager did not become Available.
   Its images come from quay.io and are pulled natively for arm64, so this is
   usually a network problem. Check:
     colima ssh -- sudo k3s kubectl get pods -n cert-manager"

    # cainjector specifically: without it the webhook caBundles stay empty and
    # every Funcom CR becomes unusable behind failurePolicy: Fail.
    deployment_available cert-manager cert-manager-cainjector \
        || die "cert-manager-cainjector is not running — the webhook CA bundles would never be filled"
    ok "cert-manager ${CERT_MANAGER_VERSION} ready (controller, webhook, cainjector)"
}

# ================================================================= phase 6 ===
# The operators. Funcom's depot ships the CRDs and the operator images but no
# deployments — their operator.sh only ever *updates* an existing install. The
# manifests under <repo>/manifests are our own reconstruction.
#
# Ordering matters in exactly one place: the four ValidatingWebhookConfigurations
# use failurePolicy: Fail and cover CREATE, UPDATE *and* DELETE. Applied before
# the operator pods are ready, they lock the CRs they protect.

manifest_files() {  # every yaml under the manifest dir, sorted
    find "$MANIFEST_DIR" -type f \( -name '*.yaml' -o -name '*.yml' \) 2>/dev/null | sort
}

# The manifests group related objects into files — the Issuer, the four
# Certificates and the four webhook configurations share one file — so ordering
# has to be decided per object, not per file. This splits every document out,
# fills in the one placeholder the manifests use, drops what is not an API
# object at all, and prints "<rank><TAB><kind><TAB><path><TAB><source>".
split_manifests() {  # split_manifests <outdir>
    python3 - "$1" "$(op_version)" "$MANIFEST_DIR" <<'PY'
import os, re, sys

outdir, opver, srcdir = sys.argv[1], sys.argv[2], sys.argv[3]
paths = []
for root, _dirs, files in os.walk(srcdir):
    for name in sorted(files):
        if name.endswith((".yaml", ".yml")):
            paths.append(os.path.join(root, name))
paths.sort()

RANK = {
    "Namespace": 10, "CustomResourceDefinition": 15, "ServiceAccount": 20,
    "Role": 25, "ClusterRole": 25, "RoleBinding": 30, "ClusterRoleBinding": 30,
    "ConfigMap": 35, "Secret": 35, "Issuer": 40, "ClusterIssuer": 40,
    "Certificate": 45, "Service": 50, "StatefulSet": 60, "Deployment": 60,
    # last, always: failurePolicy Fail plus operators that are not up yet locks
    # every custom resource these webhooks cover.
    "ValidatingWebhookConfiguration": 90, "MutatingWebhookConfiguration": 90,
}
# Component configuration, not cluster objects. scheduler-config.yaml is copied
# into the VM by phase 4; applying it would fail with "no matches for kind".
NOT_API_OBJECTS = {"KubeSchedulerConfiguration", "KubeletConfiguration"}

count = 0
for path in paths:
    text = open(path, encoding="utf-8", errors="replace").read()
    text = text.replace("${OPERATOR_VERSION}", opver)
    if "${" in text:
        leftover = sorted(set(re.findall(r"\$\{[A-Za-z_][A-Za-z0-9_]*\}", text)))
        if leftover:
            print("unresolved placeholder(s) in %s: %s" % (path, " ".join(leftover)),
                  file=sys.stderr)

    parts, current = [], []
    for line in text.splitlines(True):
        if line.rstrip() == "---":
            parts.append("".join(current)); current = []
        else:
            current.append(line)
    parts.append("".join(current))

    docs = []
    for part in parts:
        if re.search(r"(?m)^apiVersion:", part):
            docs.append(part)
        elif docs:
            # no apiVersion of its own: this was a "---" inside a block scalar,
            # not a document break. Put it back where it came from.
            docs[-1] += "---\n" + part

    for doc in docs:
        match = re.search(r"(?m)^kind:[ \t]*([A-Za-z0-9]+)", doc)
        kind = match.group(1) if match else "Unknown"
        if kind in NOT_API_OBJECTS:
            continue
        count += 1
        out = os.path.join(outdir, "%04d-%s.yaml" % (count, kind))
        with open(out, "w", encoding="utf-8") as handle:
            handle.write(doc)
        print("%d\t%s\t%s\t%s" % (RANK.get(kind, 55), kind, out, os.path.basename(path)))
PY
}

operators_ready() {
    local d
    for d in battlegroupoperator databaseoperator serveroperator utilitiesoperator; do
        deployment_available "$OPERATOR_NAMESPACE" "${d}-controller-manager" || return 1
    done
    return 0
}

phase_operators() {
    banner "6 · Funcom operators"

    depot_complete || die "phase 2 has not completed"
    [ -d "$MANIFEST_DIR" ] || die \
"no manifest directory at $MANIFEST_DIR.
   Phase 6 applies the operator Deployments/RBAC/Certificates/Webhooks from
   there; they are part of this repository, not of the depot."
    local nman
    nman="$(manifest_files | wc -l | tr -d ' ')"
    [ "$nman" -gt 0 ] || die "no yaml files under $MANIFEST_DIR"

    if operators_ready && [ "$FORCE" != "1" ]; then
        skip "all four operators are already running"
        return
    fi

    # 1. namespace
    if k get ns "$OPERATOR_NAMESPACE" >/dev/null 2>&1; then
        skip "namespace $OPERATOR_NAMESPACE exists"
    else
        info "creating namespace $OPERATOR_NAMESPACE"
        k create ns "$OPERATOR_NAMESPACE" >/dev/null || die "could not create the namespace"
    fi

    # 2. CRDs, straight from the depot. rbac-update.yaml sits in the same
    #    directory but holds four ClusterRoles rather than CRDs, so it is
    #    applied separately in the next step.
    local crd_dir f applied=0
    crd_dir="$DEPOT_ROOT/linux-depot/images/operators/crds"
    info "applying CRDs from the depot"
    for f in "$crd_dir"/*.yaml; do
        grep -q 'kind:[[:space:]]*CustomResourceDefinition' "$f" || continue
        kapply_file "$f"
        applied=$((applied + 1))
    done
    ok "$applied CRDs applied"

    # 3. Funcom's own four operator ClusterRoles. They ship in the CRD folder,
    #    and the bindings in our rbac manifest point at them by name — a missing
    #    role is accepted at apply time and produces four controllers that log
    #    "forbidden" once and then do nothing.
    if [ -f "$crd_dir/rbac-update.yaml" ]; then
        info "applying Funcom's operator ClusterRoles (crds/rbac-update.yaml)"
        kapply_file "$crd_dir/rbac-update.yaml"
    else
        warn "no rbac-update.yaml in the depot — the operators may lack permissions"
    fi

    # 4. our manifests, one document at a time, dependencies first
    local docs_dir index
    docs_dir="$TMP_DIR/docs"; index="$TMP_DIR/manifest-index"
    mkdir -p "$docs_dir"
    split_manifests "$docs_dir" > "$index" || die "could not read the manifests in $MANIFEST_DIR"
    [ -s "$index" ] || die "no applicable Kubernetes objects found in $MANIFEST_DIR"

    info "applying $(wc -l < "$index" | tr -d ' ') objects from $MANIFEST_DIR"
    local rank kind path src
    while IFS=$'\t' read -r rank kind path src; do
        [ -n "$path" ] || continue
        [ "$rank" = "90" ] && continue
        info "  $kind ($src)"
        kapply_file "$path"
    done < <(sort -n -k1,1 "$index")

    # 5. the operators have to be up, and their certificates issued, before the
    #    webhooks are switched on
    info "waiting for the operator deployments (the images are already local)"
    k wait --for=condition=Available deployment --all -n "$OPERATOR_NAMESPACE" --timeout=300s >/dev/null 2>&1 \
        || die \
"the operator deployments did not become Available.
   Check:  colima ssh -- sudo k3s kubectl -n $OPERATOR_NAMESPACE get pods
   Two usual causes: the sidecar image must be $KUBE_RBAC_PROXY_IMAGE
   (bitnami/kube-rbac-proxy:latest no longer exists), and the manager images
   must already be in containerd — there is no pull secret for registry.funcom.com."

    info "waiting for the webhook serving certificates"
    k wait --for=condition=Ready certificate --all -n "$OPERATOR_NAMESPACE" --timeout=180s >/dev/null 2>&1 \
        || die \
"the serving certificates did not become Ready.
   They come from the self-signed Issuer in our manifests; check
     colima ssh -- sudo k3s kubectl -n $OPERATOR_NAMESPACE get certificate,issuer"

    # 6. webhooks last
    local nwebhook=0
    while IFS=$'\t' read -r rank kind path src; do
        [ "$rank" = "90" ] || continue
        info "applying $kind ($src)"
        kapply_file "$path"
        nwebhook=$((nwebhook + 1))
    done < <(sort -n -k1,1 "$index")
    [ "$nwebhook" -gt 0 ] || warn "no ValidatingWebhookConfiguration found in $MANIFEST_DIR"

    # The caBundle is injected by cert-manager's cainjector, not by us. An empty
    # bundle means every affected CR is about to become unmanageable: with
    # failurePolicy Fail the API server rejects anything it cannot validate, and
    # creating the world in phase 8 is the first thing that would hit it. So wait
    # for the injection rather than sleeping a fixed five seconds and hoping —
    # the previous version warned once and then reported the phase as successful.
    local cfg bundle missing waited=0
    while : ; do
        missing=""
        while IFS= read -r cfg; do
            [ -n "$cfg" ] || continue
            bundle="$(trim "$(k get validatingwebhookconfiguration "$cfg" -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null || true)")"
            [ -n "$bundle" ] || missing="$missing $cfg"
        done <<EOF
$(k get validatingwebhookconfiguration -o name 2>/dev/null | sed 's|.*/||' | grep -i operator || true)
EOF
        [ -z "$missing" ] && break
        [ "$waited" -lt 120 ] || die \
"cert-manager never injected a CA bundle into:$missing
   Those webhooks use failurePolicy: Fail, so world creation would be rejected.
   Check the injector: colima ssh -- sudo k3s kubectl logs -n cert-manager \\
     deploy/cert-manager-cainjector --tail=50"
        [ "$waited" = 0 ] && info "  waiting for cert-manager to inject the webhook CA bundles"
        sleep 5; waited=$((waited + 5))
    done
    ok "all webhook CA bundles injected"

    operators_ready || die "operators are applied but not all Available"
    ok "operators running"
}

# ================================================================= phase 7 ===
# The three Apple Silicon fixes that live in images or on disk rather than in
# YAML. Each one is described in README.md; each is idempotent.

docker_env() {
    local sock="$HOME/.colima/$COLIMA_PROFILE/docker.sock"
    [ -S "$sock" ] || die \
"colima's docker socket is missing ($sock).
   Phase 7 builds two images with the docker daemon inside the VM."
    export DOCKER_HOST="unix://$sock"
}

fix_db_utils() {
    local bg img tarball armtar
    bg="$(bg_version)"
    img="$FUNCOM_REGISTRY/seabass-server-db-utils:$bg"
    tarball="$DEPOT_ROOT/arm-images/db-utils-patched.tar"
    armtar="$DEPOT_ROOT/arm-images/db-utils-patched-arm64.tar"

    if [ -f "$armtar" ] && [ "$FORCE" != "1" ]; then
        skip "db-utils patch image already built"
    else
        info "patching db-utils api.py (Funcom's EOF livelock — it OOMs the VM otherwise)"
        docker load -i "$DEPOT_ROOT/linux-depot/images/battlegroup/server-db-utils.tar" >/dev/null \
            || die "docker load failed for server-db-utils.tar"

        docker rm -f dune-dbutils-patch >/dev/null 2>&1 || true
        DOCKER_HELPER_RUNNING=1
        docker run -d --name dune-dbutils-patch --platform linux/amd64 \
            --entrypoint sleep "$img" infinity >/dev/null \
            || die "could not start a helper container from $img"

        cat > "$TMP_DIR/api-patch.py" <<'PY'
# Insert one yield into db-utils' __run_cmd. At EOF read() returns b'' at once,
# the loop never hands control back to the event loop, get_returncode() stays
# None forever and every iteration registers another asyncio timer until memory
# runs out. One `await asyncio.sleep(0)` breaks the livelock.
import sys
path = "/root/PSQL/funcomdb/installation/api.py"
anchor = "                exit_code = transport.get_returncode()"
fix = "                await asyncio.sleep(0)\n"
src = open(path).read()
if fix + anchor in src:
    print("ALREADY-PATCHED"); sys.exit(0)
if anchor not in src:
    print("ANCHOR-MISSING"); sys.exit(1)
open(path, "w").write(src.replace(anchor, fix + anchor, 1))
print("PATCHED")
PY
        local result
        result="$(docker exec -i dune-dbutils-patch python3 - < "$TMP_DIR/api-patch.py" | tr -d '\r')"
        case "$result" in
            PATCHED|ALREADY-PATCHED) info "  api.py: $result" ;;
            *) die \
"could not patch api.py inside $img (got '$result').
   The anchor line moved — this build differs from the one this was written for." ;;
        esac

        # docker commit records the *container's* config, and the container was
        # started with --entrypoint sleep. The db-utils pods set only args and
        # rely on the image entrypoint, so it has to be restored explicitly.
        local ep cmd
        ep="$(docker image inspect -f '{{json .Config.Entrypoint}}' "$img")"
        cmd="$(docker image inspect -f '{{json .Config.Cmd}}' "$img")"
        set -- dune-dbutils-patch "$img"
        [ "$cmd" != "null" ] && set -- --change "CMD $cmd" "$@"
        [ "$ep" != "null" ]  && set -- --change "ENTRYPOINT $ep" "$@"
        docker commit "$@" >/dev/null || die "docker commit failed"
        docker rm -f dune-dbutils-patch >/dev/null 2>&1 || true
        DOCKER_HELPER_RUNNING=0

        docker save -o "$tarball" "$img" || die "docker save failed for $img"
        run_slow "rearch db-utils" rearch_one "$tarball" "$armtar" \
            || die "rearch failed for $tarball"
        rm -f "$tarball"
        ok "db-utils patched image built"
    fi

    push_tarball_to_vm "$armtar" || die "could not place db-utils-patched-arm64.tar in the VM"
    info "  importing patched db-utils"
    import_tarball "$(basename "$armtar")" || die "containerd import failed for the patched db-utils"
}

fix_rabbitmq() {
    local bg img armtar
    bg="$(bg_version)"
    img="$FUNCOM_REGISTRY/seabass-server-rabbitmq:$bg"
    armtar="$DEPOT_ROOT/arm-images/rabbitmq-hybrid-arm64.tar"

    if [ -f "$armtar" ] && [ "$FORCE" != "1" ]; then
        skip "RabbitMQ hybrid image already built"
    else
        info "building the RabbitMQ hybrid (native arm64 base + Funcom's own certificates)"
        info "  Erlang's BEAM JIT does not survive Rosetta; the game queue is TLS-only,"
        info "  so the certificates baked into Funcom's image have to come along."
        docker load -i "$DEPOT_ROOT/linux-depot/images/battlegroup/server-rabbitmq.tar" >/dev/null \
            || die "docker load failed for server-rabbitmq.tar"

        local ctx="$TMP_DIR/rmq"
        mkdir -p "$ctx"
        docker rm -f dune-rmq-certs >/dev/null 2>&1 || true
        DOCKER_HELPER_RUNNING=1
        docker create --name dune-rmq-certs --platform linux/amd64 "$img" >/dev/null \
            || die "could not create a container from $img"
        local pem
        for pem in cacert.pem cert.pem key.pem; do
            docker cp "dune-rmq-certs:/etc/rabbitmq/$pem" "$ctx/$pem" \
                || die "could not extract /etc/rabbitmq/$pem from $img"
        done
        docker rm -f dune-rmq-certs >/dev/null 2>&1 || true
        DOCKER_HELPER_RUNNING=0

        cat > "$ctx/Dockerfile" <<EOF
# Native arm64 RabbitMQ carrying the certificates from the user's own copy of
# Funcom's image. Nothing here is redistributed: the certificates are copied
# locally, at build time, from a file the user downloaded themselves.
FROM $RABBITMQ_BASE_IMAGE
COPY cacert.pem cert.pem key.pem /etc/rabbitmq/
RUN chmod 555 /etc/rabbitmq/cacert.pem /etc/rabbitmq/cert.pem /etc/rabbitmq/key.pem
EOF
        docker build --platform linux/arm64 -t "$img" "$ctx" \
            || die "docker build failed for the RabbitMQ hybrid (network needed for $RABBITMQ_BASE_IMAGE)"
        docker save -o "$armtar" "$img" || die "docker save failed for the hybrid image"
        ok "RabbitMQ hybrid built and tagged as $img"
    fi

    push_tarball_to_vm "$armtar" || die "could not place rabbitmq-hybrid-arm64.tar in the VM"
    info "  importing RabbitMQ hybrid"
    import_tarball "$(basename "$armtar")" || die "containerd import failed for the RabbitMQ hybrid"
}

# Build the SIGBUS handler that emulates the unaligned atomic properly.
#
# This replaces the old one-byte f0->90 patch. That patch removed the *fault* by
# removing the *atomicity*, and the cost is not theoretical: measured in the real
# server image, eight threads incrementing the same granule-crossing counter
# 100000 times each landed at 211501 of 800000 — 74 % of the property-dirty
# marks, and with them their replication updates, silently dropped. The handler
# reaches exactly 800000.
#
# Build note: zig cannot be used here. `zig cc -target x86_64-linux-gnu` produces
# an ELF that Rosetta rejects with "rosetta error: bss_size overflow" (the BSS is
# a few hundred bytes; it is the segment layout), and zig rejects the linker
# flags that would change it. A static musl build does run, but LD_PRELOAD has no
# effect on static binaries. So we build with the target distribution's own gcc
# inside an amd64 container.
build_atomic_handler() {
    local src="$SCRIPT_PATH/atomic-emulation/unaligned_atomic.c"
    local stage="$DEPOT_ROOT/atomic"
    local so="$stage/unaligned_atomic.so"

    [ -f "$src" ] || die "missing $src — the atomic handler source is part of this repo"

    if [ -f "$so" ] && [ "$so" -nt "$src" ] && [ "$FORCE" != "1" ]; then
        skip "atomic handler already built ($so)"
        return 0
    fi

    info "building the unaligned-atomic SIGBUS handler with the target gcc"
    mkdir -p "$stage"
    cp "$src" "$stage/" || die "could not stage $src"
    docker_env
    docker run --rm --platform linux/amd64 \
        -v "$stage:/src" -w /src ubuntu:24.04 \
        sh -c 'apt-get update -qq >/dev/null 2>&1 \
               && apt-get install -y -qq gcc >/dev/null 2>&1 \
               && gcc -shared -fPIC -O2 -o unaligned_atomic.so unaligned_atomic.c' \
        || die "could not build unaligned_atomic.so"
    [ -s "$so" ] || die "the handler build produced no output"
    ok "handler built ($(wc -c <"$so" | tr -d ' ') bytes)"
}

# Put the handler where the game server can load it and tell the server pods to
# preload it. Both steps need the world to exist, so this runs in phase 10.
#
# The .so goes on the PVC rather than into the image: it then survives image
# re-imports and pod re-creation, which is exactly what the old byte patch did
# not. The environment variable is delivered through a labelled secret — the
# ServerSets carry `envSecretSelectors` matching
# igw.funcom.com/env-for-server=default, so nothing operator-managed is touched.
install_atomic_handler() {
    local so="$DEPOT_ROOT/atomic/unaligned_atomic.so"
    local ns pvc
    [ -f "$so" ] || { warn "no built handler at $so — run phase 7"; return 0; }
    ns="$(world_namespace)"
    [ -n "$ns" ] || { warn "no world namespace yet — skipping handler install"; return 0; }

    pvc="$(trim "$(vmq sudo sh -c \
        "ls -d /var/lib/rancher/k3s/storage/*-pvc/Saved 2>/dev/null | head -1")")"
    if [ -z "$pvc" ]; then
        warn "the game PVC is not mounted yet — re-run phase 10 once the pods have started"
        return 0
    fi

    info "installing the atomic handler onto the game volume"
    # $DEPOT_ROOT lives under $HOME, and colima mounts $HOME into the VM at the
    # same path — so the VM can read the built handler directly.
    vmq sudo cp "$so" "$pvc/unaligned_atomic.so" \
        || die "could not copy the handler onto the PVC"
    vmq sudo sh -c "chown 1000:nogroup '$pvc/unaligned_atomic.so'; chmod 0755 '$pvc/unaligned_atomic.so'" \
        || warn "could not fix ownership of the handler"

    # Build the manifest locally and feed it to a single kubectl. Generating it
    # with one VM call and piping into a second one does not work — the YAML
    # never reaches the second command's stdin ("no objects passed to apply").
    info "publishing LD_PRELOAD through a labelled secret"
    # Write the manifest into the VM first and apply it from there: the kubectl
    # wrapper runs over `colima ssh` and does not forward stdin, so piping a
    # manifest into `k apply -f -` silently yields "no objects passed to apply".
    printf '%s\n' \
"apiVersion: v1
kind: Secret
metadata:
  name: rosetta-atomic-env
  namespace: $ns
  labels:
    igw.funcom.com/env-for-server: default
type: Opaque
stringData:
  LD_PRELOAD: /home/dune/server/DuneSandbox/Saved/unaligned_atomic.so" \
        | vm_write_file /tmp/rosetta-atomic-env.yaml 0600 \
        || die "could not stage the secret manifest in the VM"
    k apply -f /tmp/rosetta-atomic-env.yaml >/dev/null \
        || die "could not apply the rosetta-atomic-env secret"

    # The handler only helps if the instruction still faults. If an older run of
    # this repo left the one-byte patch in place, nothing faults, the handler
    # never fires, and the increments are lost again — with no visible symptom.
    local patched
    patched="$(trim "$(vmq sudo sh -c \
        "find /var/lib/rancher/k3s/agent/containerd -maxdepth 12 -path '*/home/dune/server/DuneSandbox/Binaries/Linux/DuneSandboxServer-Linux-Shipping' -exec od -An -tx1 -j 167649049 -N 1 {} \; 2>/dev/null | tr -d ' ' | grep -c '^90$' || true")")"
    if [ "${patched:-0}" != "0" ]; then
        warn "$patched layer(s) still carry the old one-byte patch — reverting them"
        vmq sudo sh -c "for f in \$(find /var/lib/rancher/k3s/agent/containerd -maxdepth 12 -path '*/home/dune/server/DuneSandbox/Binaries/Linux/DuneSandboxServer-Linux-Shipping' 2>/dev/null); do
            if [ \"\$(od -An -tx1 -j 167649049 -N 1 \"\$f\" | tr -d ' \n')\" = '90' ]; then
                cp \"\$f\" \"\$f.tmp\" && printf '\\360' | dd of=\"\$f.tmp\" bs=1 seek=167649049 count=1 conv=notrunc status=none && mv \"\$f.tmp\" \"\$f\"
            fi
        done" || warn "could not revert the byte patch"
    fi
    ok "atomic handler active (LD_PRELOAD via rosetta-atomic-env)"
}

phase_fixes() {
    banner "7 · Apple Silicon fixes"

    depot_complete || die "phase 2 has not completed"
    phase_vm_done  || die "the VM is not running"
    docker_env

    fix_db_utils
    fix_rabbitmq
    build_atomic_handler
    ok "fixes applied"
}

# ================================================================= phase 8 ===
# The world. Funcom's own world.sh derives the world name from the token,
# generates the RabbitMQ secret and the database passwords, fills their template
# and creates the CR. We prepare the ground, feed it the answers over a pipe and
# then correct two things it cannot know about.

read_token() {  # prints the token; never logs it, never puts it in argv
    local token=""
    if [ -n "$TOKEN_FILE" ]; then
        [ -f "$TOKEN_FILE" ] || die "token file not found: $TOKEN_FILE"
        local perms
        perms="$(stat -f '%Lp' "$TOKEN_FILE")"
        case "$perms" in
            600|400|0600|0400) : ;;
            *) warn "$TOKEN_FILE has mode $perms — chmod 600 it" ;;
        esac
        token="$(tr -d '\r\n' < "$TOKEN_FILE")"
    else
        [ "$ASSUME_YES" = "1" ] && die "no --token-file given and --yes forbids prompting"
        require_tty
        printf 'Self-hosting token from account.duneawakening.com (input hidden): ' > /dev/tty
        IFS= read -r -s token < /dev/tty
        printf '\n' > /dev/tty
    fi
    [ -n "$token" ] || die "empty token"
    case "$token" in
        eyJ*) : ;;
        *) die "that does not look like a JWT (it should start with 'eyJ')" ;;
    esac
    printf '%s' "$token"
}

region_index() {  # region_index <name> — read the order out of Funcom's script
    local name="$1" world_sh="$DEPOT_ROOT/linux-depot/scripts/setup/world.sh"
    python3 - "$world_sh" "$name" <<'PY'
import re, sys
path, want = sys.argv[1], sys.argv[2]
idx = ""
for line in open(path, encoding="utf-8", errors="replace"):
    if "regions=(" in line:
        items = re.findall(r'"([^"]*)"', line)
        for i, item in enumerate(items, start=1):
            if item.lower() == want.lower():
                idx = str(i)
        break
print(idx)
PY
}

world_namespace() {
    k get ns -o name 2>/dev/null | tr -d '\r' | sed 's|namespace/||' \
        | grep "^${BATTLEGROUP_NS_PREFIX}" | head -1
}

phase_world_done() {
    local ns; ns="$(world_namespace)"
    [ -n "$ns" ] || return 1
    local bg; bg="$(trim "$(k get battlegroup -n "$ns" -o name 2>/dev/null | head -1)")"
    [ -n "$bg" ]
}

prepare_world_environment() {
    # Funcom's scripts expect /home/dune/.dune to exist and be writable, and
    # battlegroup.sh later looks for the depot under .dune/download. The
    # ownership has to be resolved outside the sudo shell — inside it, id
    # answers for root, and world.sh runs as the ordinary user.
    local vm_uid vm_gid
    vm_uid="$(trim "$(vmq id -u)")"
    vm_gid="$(trim "$(vmq id -g)")"
    [ -n "$vm_uid" ] && [ -n "$vm_gid" ] || die "could not determine the VM user"
    vmq sudo sh -c "mkdir -p /home/dune/.dune && chown $vm_uid:$vm_gid /home/dune/.dune" \
        || die "could not create /home/dune/.dune in the VM"
    vmq sudo sh -c "ln -sfn '$DEPOT_ROOT/linux-depot' /home/dune/.dune/download" || true

    if ! vmq sh -c 'command -v jq >/dev/null'; then
        info "installing jq in the VM (world.sh decodes the token with it)"
        vmq sudo sh -c 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq jq' \
            || die "could not install jq in the VM"
    fi

    vmq test -f "$DEPOT_ROOT/linux-depot/scripts/setup/world.sh" \
        || die "the depot is not visible inside the VM at $DEPOT_ROOT — is it under \$HOME?"
}

# The CR that world.sh creates needs two corrections, computed here and applied
# as one JSON patch:
#   * the image tag. world.sh hardcodes 0-0-shipping, which is a placeholder;
#     Funcom's own battlegroup.sh normally rewrites it from version.txt.
#   * the Hagga Basin memory limit. The template says 12Gi, and because only a
#     limit is set, that also becomes the request. The map idles near 11 GiB.
#
# The CR is read from stdin, never from an argument: it carries the auth token
# in the server arguments, and arguments are world-readable in the process list.
build_world_patch() {  # <stdin: CR json>  build_world_patch <tag> <memory or empty>
    # The program goes in through -c, not through stdin: `python3 - <<'PY'` would
    # hand the here-document to the interpreter as the script, leaving nothing on
    # stdin for json.load to read. Passing the CR as an argument is not an option
    # either — it carries the auth token, and arguments are world-readable in the
    # process list. So: program via -c, data via stdin.
    python3 -c '
import json, sys
doc = json.load(sys.stdin)
tag, mem = sys.argv[1], sys.argv[2]
ops = []

def esc(part):
    return str(part).replace("~", "~0").replace("/", "~1")

def walk(node, path):
    if isinstance(node, dict):
        for key, value in node.items():
            here = path + [key]
            if key == "image" and isinstance(value, str) and value.endswith(":0-0-shipping"):
                ops.append({"op": "replace",
                            "path": "/" + "/".join(esc(p) for p in here),
                            "value": value[: -len(":0-0-shipping")] + ":" + tag})
            elif key == "memory" and value == "12Gi" and mem:
                ops.append({"op": "replace",
                            "path": "/" + "/".join(esc(p) for p in here),
                            "value": mem})
            else:
                walk(value, here)
    elif isinstance(node, list):
        for i, value in enumerate(node):
            walk(value, path + [str(i)])

walk(doc, [])
print(json.dumps(ops))
' "$1" "$2"
}

dotnet_env_secret() {
    cat <<'EOF'
# .NET 8 maps its JIT pages twice under W^X, which binary translators cannot
# follow: the director, text router and gateway die inside Rosetta itself
# ("BasicBlock requested for unrecognized address") until this is switched off.
# The operators pick the values up through these labels and inject them as
# envFrom into the three .NET workloads.
apiVersion: v1
kind: Secret
metadata:
  name: dotnet-rosetta-env
  labels:
    igw.funcom.com/env-for-battlegroup-director: "default"
    igw.funcom.com/env-for-text-router: "default"
    igw.funcom.com/env-for-server-gateway: "default"
type: Opaque
stringData:
  DOTNET_EnableWriteXorExecute: "0"
  DOTNET_TieredCompilation: "0"
EOF
}

phase_world() {
    banner "8 · world creation"

    # An existing battlegroup means world.sh has run, but NOT that the CR has been
    # corrected: the image tags may still be Funcom's 0-0-shipping placeholder and
    # the Hagga Basin limit still 12Gi. Skipping the whole phase here left a world
    # that could never pull an image. So skip only the creation and always fall
    # through to the corrections, which are idempotent (an empty patch is a no-op).
    if phase_world_done && [ "$FORCE" != "1" ]; then
        local ns; ns="$(world_namespace)"
        skip "a battlegroup already exists in $ns — checking its configuration"
    else
        operators_ready || die "the operators are not running — run phase 6 first"

        prepare_world_environment

    [ -n "$WORLD_NAME" ] || WORLD_NAME="$(ask 'Name of your world (max 50 characters): ')"
    [ -n "$WORLD_NAME" ] || die "the world needs a name"
    [ ${#WORLD_NAME} -le 50 ] || die "the world name must be at most 50 characters"

    if [ -z "$WORLD_REGION" ]; then
        info "regions: Asia · Europe · North America · Oceania · South America"
        WORLD_REGION="$(ask 'Region: ')"
    fi
    local ridx
    ridx="$(trim "$(region_index "$WORLD_REGION")")"
    [ -n "$ridx" ] || die \
"'$WORLD_REGION' is not one of the regions Funcom accepts.
   Exactly one of: Asia, Europe, North America, Oceania, South America.
   ('Europe West' and similar are rejected by the backend.)"

    local token
    token="$(read_token)"

    info "handing over to Funcom's world.sh (name, region and token go in over a pipe)"
    # The token reaches world.sh on stdin only: never as an argument, so it never
    # shows up in the process list, and never echoed, because stdin is not a tty.
    set +e
    printf '%s\n%s\n%s\n' "$WORLD_NAME" "$ridx" "$token" \
        | vm bash "$DEPOT_ROOT/linux-depot/scripts/setup/world.sh"
    local rc=$?
    set -e
    token=""
    unset token
    [ $rc -eq 0 ] || die \
"world.sh exited with $rc.
   If it got out of step with the answers we fed it, run it by hand:
     colima ssh -- bash $DEPOT_ROOT/linux-depot/scripts/setup/world.sh"

    phase_world_done || die "world.sh finished but no battlegroup CR appeared"

        ok "world created"
    fi

    local ns bg
    ns="$(world_namespace)"
    [ -n "$ns" ] || die "no battlegroup namespace found after world creation"
    bg="${ns#$BATTLEGROUP_NS_PREFIX}"
    info "battlegroup $bg in namespace $ns"

    # --- correction 1+2: image tag and memory limit -------------------------
    local mem=""
    case "$SERVER_MEMORY" in
        keep) info "leaving the template's 12Gi limit alone (--server-memory keep)" ;;
        auto)
            # Leave room for the second map (2Gi), the database, both queues and
            # the .NET services, plus kubelet overhead.
            local budget=$(( VM_MEMORY_GB - 10 ))
            [ "$budget" -lt 12 ] && budget=12
            [ "$budget" -gt 40 ] && budget=40
            mem="${budget}Gi"
            ;;
        *) mem="$SERVER_MEMORY" ;;
    esac

    local patch
    patch="$(k get battlegroup "$bg" -n "$ns" -o json | build_world_patch "$(bg_version)" "$mem")"
    if [ "$patch" = "[]" ]; then
        skip "no image tag or memory corrections needed"
    else
        info "correcting image tags to $(bg_version)${mem:+ and the Hagga Basin limit to $mem}"
        # The patch itself holds only image references and memory sizes — no
        # secret — so passing it as an argument is fine.
        k patch battlegroup "$bg" -n "$ns" --type=json -p "$patch" >/dev/null \
            || die "could not patch the battlegroup CR"
        # keep the on-disk spec consistent for later battlegroup.sh runs
        vmq sudo sh -c "sed -i 's/:0-0-shipping/:$(bg_version)/g' '/home/dune/.dune/$bg.yaml' 2>/dev/null || true"
        ok "battlegroup CR corrected"
    fi

    # --- correction 3: the .NET services need their Rosetta env -------------
    info "adding the .NET/Rosetta environment secret"
    dotnet_env_secret | kin apply -n "$ns" -f - >/dev/null || die "could not create dotnet-rosetta-env"

    # The operators inject the secret through those labels when they build the
    # director, text router and gateway deployments. If they built them before
    # the secret existed, the deployments have to be rebuilt — deleting the pods
    # is not enough, because envFrom is part of the deployment the operator owns.
    local waited=0 dotnet_deploys="" with_env=""
    while [ "$waited" -lt 120 ]; do
        dotnet_deploys="$(k get deploy -n "$ns" -o name 2>/dev/null | tr -d '\r' | grep -E -- '-(bgd|tr|sgw)-deploy$' || true)"
        with_env="$(trim "$(k get deploy -n "$ns" -o jsonpath='{range .items[*]}{.spec.template.spec.containers[*].envFrom[*].secretRef.name}{"\n"}{end}' 2>/dev/null | grep -c dotnet-rosetta-env || true)")"
        [ -n "$dotnet_deploys" ] && [ "$with_env" != "0" ] && break
        sleep 10
        waited=$((waited + 10))
    done

    if [ -z "$dotnet_deploys" ]; then
        ok "secret in place before the operators create the .NET workloads"
    elif [ "$with_env" = "0" ]; then
        warn "the .NET deployments predate the secret — recreating them so the operators pick it up"
        local dep
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            k delete -n "$ns" "$dep" >/dev/null 2>&1 || true
        done <<EOF
$dotnet_deploys
EOF
    else
        ok ".NET workloads carry the Rosetta environment"
    fi

    # A freshly created battlegroup is stopped. Nothing downstream starts on its
    # own, so without this the cluster sits at PHASE=Stopped forever and phase 10
    # waits for maps that were never asked to boot. Funcom's battlegroup.sh does
    # the same thing (spec.stop=false) and retries the same way: right after the
    # operators come up the validating webhook may not have endpoints yet, and
    # failurePolicy is Fail, so the patch is rejected for a few seconds.
    local bg_stop; bg_stop="$(k get battlegroup "$bg" -n "$ns" -o jsonpath='{.spec.stop}' 2>/dev/null || true)"
    if [ "$bg_stop" = "false" ]; then
        skip "battlegroup is already started"
    else
        info "starting the battlegroup"
        local waited=0 err
        while : ; do
            err="$(k patch battlegroup "$bg" -n "$ns" --type=merge -p '{"spec":{"stop":false}}' 2>&1 >/dev/null)" && break
            case "$err" in
                *"no endpoints available"*|*"failed calling webhook"*)
                    [ "$waited" -lt 120 ] || die "the battlegroup operator webhook never became ready:
   $err"
                    [ "$waited" = 0 ] && info "  waiting for the operator webhook"
                    sleep 5; waited=$((waited + 5)) ;;
                *) die "could not start the battlegroup: $err" ;;
            esac
        done
        ok "battlegroup started"
    fi

    info "the operators now build the world — this takes a while (database schema, partitions, both maps)"
}

# ================================================================= phase 9 ===
# Network. Three pieces, none of which survive a VM restart, which is why this
# is a phase of its own rather than a step inside phase 1.

mq_game_nodeport() {  # the port players' join queue actually arrives on
    local ns bg
    ns="$(world_namespace)"; [ -n "$ns" ] || return 1
    bg="${ns#$BATTLEGROUP_NS_PREFIX}"
    trim "$(k get svc -n "$ns" "${bg}-mq-game-svc" \
        -o jsonpath='{.spec.ports[?(@.port==5672)].nodePort}' 2>/dev/null || true)"
}

pf_anchor_content() {  # pf_anchor_content <nodeport, may be empty>
    if [ -z "$1" ]; then
        cat <<EOF
# Dune: Awakening — LAN traffic into the colima VM.
# Generated by dune-bootstrap.sh (phase 9). Regenerate rather than hand-edit.
#
# The RabbitMQ node port is not known yet (no world), so only the game ports are
# forwarded. Re-run phase 9 once the world exists — without the queue port
# nobody gets past the join screen, and nothing reports an error.

rdr pass on $LAN_IFACE inet proto udp from any to $LAN_IP port $GAME_PORT_LOW:$GAME_PORT_HIGH -> $VM_IP
EOF
        return
    fi
    cat <<EOF
# Dune: Awakening — LAN traffic into the colima VM.
# Generated by dune-bootstrap.sh (phase 9). Regenerate rather than hand-edit.
#
#   game client on the LAN
#     -> $LAN_IP ($LAN_IFACE, this Mac)
#       -> $VM_IP (colima)
#         -> DNAT inside the VM to the interface the game servers bind on
#
# UDP $GAME_PORT_LOW-$GAME_PORT_HIGH  the game servers themselves. The whole range is forwarded
#                     so extra server instances need no pf change.
# TCP $1            the RabbitMQ game queue. Without it nobody reaches the
#                     join queue, and the failure is silent.

rdr pass on $LAN_IFACE inet proto udp from any to $LAN_IP port $GAME_PORT_LOW:$GAME_PORT_HIGH -> $VM_IP
rdr pass on $LAN_IFACE inet proto tcp from any to $LAN_IP port $1 -> $VM_IP
EOF
}

configure_vm_network() {
    local node_ip col0 gateway lan_net
    # The node carries two InternalIP entries — IPv4 and IPv6 — and jsonpath
    # returns both, space separated. Feeding that straight to iptables produces
    # "192.168.5.1 fd1a:...", which it rejects. Take the first IPv4.
    node_ip="$(k get nodes -o jsonpath='{range .items[0].status.addresses[?(@.type=="InternalIP")]}{.address}{"\n"}{end}' \
        | tr -d '\r' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1)"
    [ -n "$node_ip" ] || die "the node reports no IPv4 InternalIP — cannot set up forwarding"
    [ -n "$node_ip" ] || die "could not read the node's internal IP"

    col0="$(trim "$(vmq sh -c "ip -4 -o addr show | awk -v ip='$VM_IP' '\$4 ~ \"^\"ip\"/\" {print \$2; exit}'")")"
    [ -n "$col0" ] || die "no interface in the VM carries $VM_IP"

    gateway="$(trim "$(vmq sh -c "ip -4 route show default dev $col0 | awk '{print \$3; exit}'")")"
    [ -n "$gateway" ] || die "no default gateway on $col0 inside the VM"

    lan_net="$(python3 - "$LAN_IP" "$(ifconfig "$LAN_IFACE" | awk '/inet /{print $4; exit}')" <<'PY'
import ipaddress, sys
addr, mask = sys.argv[1], sys.argv[2]
if mask.startswith("0x"):
    mask = str(ipaddress.IPv4Address(int(mask, 16)))
print(ipaddress.IPv4Network(f"{addr}/{mask}", strict=False))
PY
)"
    lan_net="$(trim "$lan_net")"

    # 1. DNAT: traffic arriving on the VM's reachable address has to be steered
    #    at the interface the game servers actually bind on (hostNetwork pods
    #    take the node's internal address). It must sit before KUBE-SERVICES.
    local rule="-d $VM_IP/32 -p udp -m udp --dport $GAME_PORT_LOW:$GAME_PORT_HIGH -j DNAT --to-destination $node_ip"
    if vmq sudo sh -c "iptables -t nat -C PREROUTING $rule" 2>/dev/null; then
        skip "iptables DNAT rule already present"
    else
        info "adding iptables DNAT ($VM_IP:$GAME_PORT_LOW-$GAME_PORT_HIGH → $node_ip)"
        vmq sudo sh -c "iptables -t nat -I PREROUTING 1 $rule" \
            || die "could not add the DNAT rule inside the VM"
    fi

    # 2. Return route. Without it the answer to a LAN client leaves through the
    #    default route on the other interface and disappears: the server shows
    #    up in the browser but the connection attempt hangs.
    local have_route
    have_route="$(trim "$(vmq sh -c "ip route show $lan_net 2>/dev/null | head -1")")"
    case "$have_route" in
        *"via $gateway dev $col0"*) skip "return route to $lan_net already set" ;;
        *)
            info "setting the return route $lan_net via $gateway dev $col0"
            vmq sudo sh -c "ip route replace $lan_net via $gateway dev $col0" \
                || die "could not set the return route inside the VM"
            ;;
    esac

    # TCP for the queue needs no DNAT: it arrives locally on the VM and
    # kube-proxy's KUBE-NODEPORTS chain takes it from there.
}

configure_mac_pf() {  # configure_mac_pf <nodeport>
    local nodeport="$1" want current
    want="$(pf_anchor_content "$nodeport")"
    current="$(sudo cat "$PF_ANCHOR_FILE" 2>/dev/null || true)"

    if [ "$current" = "$want" ]; then
        skip "$PF_ANCHOR_FILE already correct"
    else
        info "writing $PF_ANCHOR_FILE"
        printf '%s\n' "$want" | sudo tee "$PF_ANCHOR_FILE" >/dev/null \
            || die "could not write $PF_ANCHOR_FILE"
        sudo chmod 0644 "$PF_ANCHOR_FILE"
    fi

    # /etc/pf.conf: three lines, and their position matters — pf insists on
    # translation rules before filter rules, so the anchors have to be spliced
    # in next to Apple's own, not appended.
    if sudo grep -q "^anchor \"$PF_ANCHOR_NAME\"" "$PF_CONF" 2>/dev/null \
       && sudo grep -q "^rdr-anchor \"$PF_ANCHOR_NAME\"" "$PF_CONF" 2>/dev/null \
       && sudo grep -q "^load anchor \"$PF_ANCHOR_NAME\"" "$PF_CONF" 2>/dev/null; then
        skip "$PF_CONF already references the dune anchor"
    else
        info "adding the dune anchor to $PF_CONF (a backup is kept)"
        sudo grep -q '^rdr-anchor "com.apple/\*"' "$PF_CONF" || die \
"$PF_CONF does not look like the stock macOS file (no rdr-anchor \"com.apple/*\").
   Add these three lines by hand, keeping this order:
     rdr-anchor \"$PF_ANCHOR_NAME\"                                  (after the com.apple rdr-anchor)
     anchor \"$PF_ANCHOR_NAME\"                                      (after the com.apple anchor)
     load anchor \"$PF_ANCHOR_NAME\" from \"$PF_ANCHOR_FILE\""

        sudo cat "$PF_CONF" > "$TMP_DIR/pf.conf.orig"
        awk -v anchor="$PF_ANCHOR_NAME" -v file="$PF_ANCHOR_FILE" '
            { print }
            /^rdr-anchor "com\.apple\/\*"$/ && !rdr_done { print "rdr-anchor \"" anchor "\""; rdr_done = 1 }
            /^anchor "com\.apple\/\*"$/ && !flt_done {
                print "anchor \"" anchor "\""
                print "load anchor \"" anchor "\" from \"" file "\""
                flt_done = 1
            }
        ' "$TMP_DIR/pf.conf.orig" > "$TMP_DIR/pf.conf.new"

        sudo pfctl -n -f "$TMP_DIR/pf.conf.new" 2>/dev/null \
            || die "the rewritten $PF_CONF does not parse — nothing was changed"
        sudo cp "$PF_CONF" "$PF_CONF.dune-backup-$(date +%Y%m%d%H%M%S)"
        sudo cp "$TMP_DIR/pf.conf.new" "$PF_CONF"
    fi

    info "reloading pf"
    local pf_err
    pf_err="$(sudo pfctl -f "$PF_CONF" 2>&1 >/dev/null)" \
        || die "pfctl -f $PF_CONF failed: $pf_err"
    # pf is often already enabled; -E keeps a reference count, so only enable it
    # when it is genuinely off.
    if ! sudo pfctl -s info 2>/dev/null | grep -q '^Status: Enabled'; then
        sudo pfctl -E >/dev/null 2>&1 || warn "could not enable pf"
    fi

    local nat_rules expected=1
    [ -n "$nodeport" ] && expected=2
    nat_rules="$(sudo pfctl -a "$PF_ANCHOR_NAME" -s nat 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$nat_rules" -lt "$expected" ]; then
        warn "the dune anchor holds $nat_rules rule(s), expected $expected — check: sudo pfctl -a $PF_ANCHOR_NAME -s nat"
    else
        ok "pf forwards $nat_rules rule(s) from $LAN_IP to $VM_IP"
    fi
}

phase_network() {
    banner "9 · network path"

    # Fail here, before touching iptables in the VM, rather than half way through
    # with a raw sudo error. Everything this phase does on the Mac needs root.
    if ! sudo -n true 2>/dev/null && ! { : >/dev/tty; } 2>/dev/null; then
        die "this phase needs root on the Mac to write $PF_CONF, and there is no
   terminal to ask for a password on. Run it from a terminal:
     ./scripts/dune-bootstrap.sh network
   Everything else is already done — the cluster runs, only the port forwarding
   from the Mac into the VM is missing, so the server will not appear in the
   server browser until this has run."
    fi

    phase_vm_done || die "the VM is not running"
    [ -n "$LAN_IP" ] || detect_lan_ip
    if [ -z "$VM_IP" ]; then
        VM_IP="$(json_field "$(colima status --profile "$COLIMA_PROFILE" --json 2>/dev/null || true)" ip_address)"
    fi
    [ -n "$VM_IP" ] || die "the VM has no reachable address — it needs --network-address"

    configure_vm_network

    local nodeport
    nodeport="$(mq_game_nodeport || true)"
    if [ -z "$nodeport" ]; then
        warn "no world yet — forwarding the game ports only, and leaving the queue port out"
        warn "re-run this phase after phase 8: the node port is assigned dynamically"
    else
        info "RabbitMQ game queue is on node port $nodeport"
    fi

    configure_mac_pf "$nodeport"

    # The gateway is the only component that hands the outside address to
    # clients; if pf and the gateway disagree, nobody reaches the join queue and
    # nothing logs an error. Only that one pod is inspected — reading every
    # pod's arguments would pull the game servers' auth token through this shell
    # for no reason.
    local ns sgw_pod sgw_args sgw_port sgw_host
    ns="$(world_namespace)"
    if [ -n "$ns" ]; then
        sgw_pod="$(trim "$(k get pods -n "$ns" --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null | grep -- '-sgw-deploy-' | head -1)")"
        sgw_args=""
        [ -n "$sgw_pod" ] && sgw_args="$(k get pod -n "$ns" "$sgw_pod" -o jsonpath='{.spec.containers[*].args}' 2>/dev/null || true)"
        sgw_port="$(trim "$(printf '%s' "$sgw_args" | tr ' ' '\n' | sed -n 's/.*--RMQGamePort[=" ]*\([0-9]*\).*/\1/p' | head -1)")"
        sgw_host="$(trim "$(printf '%s' "$sgw_args" | tr ' ' '\n' | sed -n 's/.*--RMQGameHostname[=" ]*\([0-9.]*\).*/\1/p' | head -1)")"
        if [ -n "$sgw_port" ] && [ "$sgw_port" != "$nodeport" ]; then
            warn "the gateway advertises port $sgw_port but pf forwards $nodeport — re-run this phase"
        fi
        if [ -n "$sgw_host" ] && [ "$sgw_host" != "$LAN_IP" ]; then
            warn "the gateway advertises $sgw_host but this Mac is $LAN_IP"
        fi
    fi

    ok "network path configured"
    info "  none of this survives a VM restart — re-run: ./scripts/dune-bootstrap.sh network"
}

# ================================================================ phase 10 ===
# Verify. The only statement that counts is the database's: ready and alive for
# both maps is what makes them selectable in the client.

farm_state_table() {
    local ns bg
    ns="$(world_namespace)"; [ -n "$ns" ] || return 1
    bg="${ns#$BATTLEGROUP_NS_PREFIX}"
    k exec -n "$ns" "${bg}-db-dbdepl-sts-0" -- \
        psql -U postgres -p 15432 -d dune -At -F'|' \
        -c "SELECT map, ready, alive, game_addr, game_port FROM dune.farm_state ORDER BY map;" 2>/dev/null | tr -d '\r'
}

phase_verify() {
    banner "10 · verification"

    phase_world_done || die "there is no world to verify — run phase 8"

    # The atomic handler replaces the old one-byte patch. It needs the world to
    # exist (PVC + namespace), so it is installed here rather than in phase 7.
    # Installing it changes the pod environment, so any server that is already
    # running has to be recycled before it can pick the handler up.
    install_atomic_handler
    local sv_ns sv_pod
    sv_ns="$(world_namespace)"
    sv_pod="$(trim "$(k get pods -n "$sv_ns" --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null | grep sg-survival | head -1)")"
    if [ -n "$sv_pod" ]; then
        if ! k get pod -n "$sv_ns" "$sv_pod" -o jsonpath='{.spec.containers[*].env[*].name}' 2>/dev/null \
             | tr ' ' '\n' | grep -qx LD_PRELOAD; then
            info "restarting $sv_pod so it starts with the handler preloaded"
            k delete pod -n "$sv_ns" "$sv_pod" >/dev/null 2>&1 || true
        fi
    fi

    local ns bg deadline=1800 start=$SECONDS table maps_ok
    ns="$(world_namespace)"; bg="${ns#$BATTLEGROUP_NS_PREFIX}"
    info "waiting for both maps to report ready and alive (first boot takes 10–25 minutes)"

    while [ $((SECONDS - start)) -lt "$deadline" ]; do
        table="$(farm_state_table || true)"
        if [ -n "$table" ]; then
            maps_ok="$(printf '%s\n' "$table" | awk -F'|' '$2=="t" && $3=="t"' | wc -l | tr -d ' ')"
            if [ "$maps_ok" -ge 2 ]; then
                printf '\n'
                printf '%s\n' "$table" | awk -F'|' '{printf "    %-14s ready=%s alive=%s  %s:%s\n", $1, $2, $3, $4, $5}'
                ok "both maps are ready and alive"
                print_summary "$ns" "$bg"
                return 0
            fi
        fi
        sleep 30
        info "  ${C_DIM}… $((SECONDS - start))s — $(k get pods -n "$ns" --no-headers 2>/dev/null | awk '$3=="Running"' | wc -l | tr -d ' ') pods running${C_RESET}"
    done

    printf '%s\n' "${table:-<no farm_state rows yet>}" | sed 's/^/    /'
    die \
"the maps did not reach ready+alive within $((deadline / 60)) minutes.
   Useful next steps:
     ./scripts/dune-status.sh
     ./scripts/dune-status.sh log
     colima ssh -- sudo k3s kubectl get pods -n $ns
   A Survival_1 pod that dies shortly after 'Server farm is READY' means the
   one-byte fix is missing from the current layer — re-run phase 7."
}

print_summary() {
    local ns="$1" bg="$2" nodeport
    nodeport="$(mq_game_nodeport || true)"
    cat <<EOF

${C_BOLD}World is up${C_RESET}
  battlegroup   $bg
  namespace     $ns
  clients reach $LAN_IP  (UDP $GAME_PORT_LOW-$GAME_PORT_HIGH, TCP ${nodeport:-?})
  server list   the "Experimental" tab — there is no direct IP connect

${C_BOLD}Day to day${C_RESET}
  ./scripts/dune-status.sh                    status, farm_state, pods
  ./scripts/dune-status.sh log                the Hagga Basin server log
  colima ssh -- bash $DEPOT_ROOT/linux-depot/scripts/battlegroup.sh
                                              Funcom's own lifecycle CLI

${C_BOLD}After every VM restart${C_RESET}
  ./scripts/dune-bootstrap.sh network         pf, DNAT and the return route are
                                              not persistent
  (nothing — the unaligned-atomic handler lives on the game volume and is
   delivered through the rosetta-atomic-env secret, so it survives image
   re-imports and pod re-creation. Do NOT run scripts/dune-patch.sh on a
   cluster that uses the handler: the byte patch stops the fault, the handler
   then never fires, and increments are silently lost again.)
EOF
}

# ===================================================================== main ===

PHASE_NUMBERS="0 1 2 3 4 5 6 7 8 9 10"

phase_name_of() {
    case "$1" in
        0) printf 'preflight' ;;  1) printf 'vm' ;;        2) printf 'depot' ;;
        3) printf 'images' ;;     4) printf 'k3s' ;;       5) printf 'prereqs' ;;
        6) printf 'operators' ;;  7) printf 'fixes' ;;     8) printf 'world' ;;
        9) printf 'network' ;;   10) printf 'verify' ;;
    esac
}

phase_number_of() {
    case "$1" in
        0|preflight) printf '0' ;;   1|vm|colima) printf '1' ;;  2|depot|download) printf '2' ;;
        3|images|rearch) printf '3' ;; 4|k3s) printf '4' ;;      5|prereqs|prerequisites) printf '5' ;;
        6|operators) printf '6' ;;   7|fixes|fix) printf '7' ;;  8|world) printf '8' ;;
        9|network|net) printf '9' ;; 10|verify) printf '10' ;;
        *) printf '' ;;
    esac
}

run_phase() {
    local n="$1"
    CURRENT_PHASE="$n ($(phase_name_of "$n"))"
    case "$n" in
        0) phase_preflight ;;  1) phase_vm ;;        2) phase_depot ;;
        3) phase_images ;;     4) phase_k3s ;;       5) phase_prereqs ;;
        6) phase_operators ;;  7) phase_fixes ;;     8) phase_world ;;
        9) phase_network ;;   10) phase_verify ;;
    esac
    CURRENT_PHASE=""
}

usage() {
    cat <<EOF
dune-bootstrap.sh — Dune: Awakening self-hosted server on Apple Silicon

  ./dune-bootstrap.sh                 every phase, in order
  ./dune-bootstrap.sh <phase>...      only these, in the order given
  ./dune-bootstrap.sh --from 7        phase 7 onwards
  ./dune-bootstrap.sh list            list the phases

Phases
   0 preflight   hardware, macOS version, tools, Rosetta
   1 vm          colima (vz + Rosetta) with k3s
   2 depot       Steam depot 4754532 (Linux only), anonymous
   3 images      amd64 -> arm64 metadata, into the k3s image store
   4 k3s         node-external-ip, memory-focused-scheduler, kubelet limits
   5 prereqs     cert-manager, local-path, metrics-server
   6 operators   our manifests + Funcom's CRDs, webhooks last
   7 fixes       db-utils api.py, RabbitMQ hybrid, one-byte server patch
   8 world       hand over to Funcom's world.sh (asks for the token)
   9 network     pf anchor, DNAT, return route  (re-run after every VM restart)
  10 verify      farm_state ready+alive for both maps

Options
  --profile NAME          colima profile (default: $COLIMA_PROFILE)
  --cpus N                VM CPUs (default: $VM_CPUS)
  --memory GIB            VM memory (default: $VM_MEMORY_GB)
  --disk GIB              VM disk (default: $VM_DISK_GB)
  --k3s-version V         default: $K3S_VERSION_DEFAULT
  --cert-manager-version V  default: $CERT_MANAGER_VERSION_DEFAULT
  --depot DIR             default: $DEPOT_ROOT  (must be under \$HOME)
  --manifests DIR         default: $MANIFEST_DIR
  --world-name NAME       skips the prompt in phase 8
  --world-region REGION   Asia | Europe | North America | Oceania | South America
  --token-file PATH       read the self-hosting token from a file instead of
                          prompting. Never passed as an argument, never logged.
  --server-memory V       Hagga Basin memory limit: auto | keep | e.g. 24Gi
  --lan-ip IP             override the detected LAN address
  --from N / --to N       phase range
  --force                 re-run phases even when they look complete
  -y, --yes               never prompt (fails instead)
  --verbose               shell tracing (disabled around the token)
  --no-log                do not write a log file
EOF
}

main() {
    local -a wanted
    wanted=()
    local from="" to=""

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            list) usage; exit 0 ;;
            --profile) COLIMA_PROFILE="$2"; shift 2 ;;
            --cpus) VM_CPUS="$2"; shift 2 ;;
            --memory) VM_MEMORY_GB="$2"; shift 2 ;;
            --disk) VM_DISK_GB="$2"; shift 2 ;;
            --k3s-version) K3S_VERSION="$2"; shift 2 ;;
            --cert-manager-version) CERT_MANAGER_VERSION="$2"; shift 2 ;;
            --depot) DEPOT_ROOT="$2"; shift 2 ;;
            --manifests) MANIFEST_DIR="$2"; shift 2 ;;
            --world-name) WORLD_NAME="$2"; shift 2 ;;
            --world-region) WORLD_REGION="$2"; shift 2 ;;
            --token-file) TOKEN_FILE="$2"; shift 2 ;;
            --server-memory) SERVER_MEMORY="$2"; shift 2 ;;
            --lan-ip) LAN_IP_OVERRIDE="$2"; shift 2 ;;
            --from) from="$(phase_number_of "$2")"
                    [ -n "$from" ] || { printf 'unknown phase: %s\n' "$2" >&2; exit 2; }
                    shift 2 ;;
            --to)   to="$(phase_number_of "$2")"
                    [ -n "$to" ] || { printf 'unknown phase: %s\n' "$2" >&2; exit 2; }
                    shift 2 ;;
            --force) FORCE=1; shift ;;
            -y|--yes) ASSUME_YES=1; shift ;;
            --verbose) VERBOSE=1; shift ;;
            --no-log) LOGGING=0; shift ;;
            -*) printf 'unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
            *)
                local n; n="$(phase_number_of "$1")"
                [ -n "$n" ] || { printf 'unknown phase: %s\n' "$1" >&2; exit 2; }
                # ${a[@]+…} keeps this working on bash 3.2, where expanding an
                # empty array under `set -u` is an error. macOS still ships 3.2.
                wanted=(${wanted[@]+"${wanted[@]}"} "$n"); shift ;;
        esac
    done

    if [ ${#wanted[@]} -eq 0 ]; then
        local n
        for n in $PHASE_NUMBERS; do
            [ -n "$from" ] && [ "$n" -lt "$from" ] && continue
            [ -n "$to" ] && [ "$n" -gt "$to" ] && continue
            wanted=(${wanted[@]+"${wanted[@]}"} "$n")
        done
    fi
    [ ${#wanted[@]} -gt 0 ] || die "the selected phase range is empty"

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dune-bootstrap.XXXXXX")"
    mkdir -p "$STATE_DIR"

    if [ "$LOGGING" = "1" ]; then
        LOG_FILE="$STATE_DIR/bootstrap-$(date +%Y%m%d-%H%M%S).log"
        # Prompts and the token deliberately bypass this: they go to /dev/tty.
        exec > >(tee -a "$LOG_FILE") 2>&1
    fi

    printf '%s%sDune: Awakening — bootstrap%s   %s\n' "$C_BOLD" "$C_BLUE" "$C_RESET" "$(date)"
    printf '  repo %s\n  depot %s\n  profile %s\n' "$REPO_ROOT" "$DEPOT_ROOT" "$COLIMA_PROFILE"
    [ -n "$LOG_FILE" ] && printf '  log %s\n' "$LOG_FILE"

    # Phase 0 establishes facts (LAN IP above all) that later phases rely on, so
    # it runs even when it was not asked for — it is read-only and cheap.
    local first="${wanted[0]}"
    if [ "$first" != "0" ]; then
        CURRENT_PHASE="0 (preflight)"
        phase_preflight
        CURRENT_PHASE=""
    fi

    [ "$VERBOSE" = "1" ] && set -x

    local p
    for p in "${wanted[@]}"; do
        run_phase "$p"
    done

    printf '\n%sdone%s\n' "$C_GREEN$C_BOLD" "$C_RESET"
}

main "$@"
