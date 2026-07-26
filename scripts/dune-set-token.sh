#!/bin/bash
# Replace the Funcom self-hosting token in a running battlegroup.
#
# You need this whenever the token is rotated — because it expired, because it
# leaked, or because you revoked it. The symptom of a stale token is unmistakable
# once you know it: Director_InitializeDirector still succeeds, but every
# heartbeat comes back
#
#   403 ACCESS_DENIED — Could not find service authorization information
#   for Battlegroup: sh-<hostid>-<suffix>
#
# and the server quietly drops out of the in-game server list while every pod
# stays happily Running. Nothing crashes. Ask how we know.
#
# The token lives in two places, which is why doing this by hand is a bad idea:
#   * the gateway Secret (FuncomLiveServices__ServiceAuthToken)
#   * roughly thirty copies inside the BattleGroup CR, one per server set, as
#     -ini:engine:[FuncomLiveServices]:ServiceAuthToken=… in the launch arguments
#
# Usage:
#   ./dune-set-token.sh --token-file ~/.dune-fls-token
#   ./dune-set-token.sh                      # silent prompt
#   ./dune-set-token.sh --token-file X --no-restart   # patch only, restart later

set -euo pipefail

TOKEN_FILE=""
RESTART=1
PROFILE="${COLIMA_PROFILE:-default}"

while [ $# -gt 0 ]; do
    case "$1" in
        --token-file) TOKEN_FILE="${2:?}"; shift 2 ;;
        --no-restart) RESTART=0; shift ;;
        --profile)    PROFILE="${2:?}"; shift 2 ;;
        -h|--help)    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'unknown option: %s\n' "$1" >&2; exit 2 ;;
    esac
done

k() { colima ssh --profile "$PROFILE" -- sudo k3s kubectl "$@" </dev/null; }
die() { printf '\nFAILED: %s\n' "$*" >&2; exit 1; }

# kubectl patch has no way to take a patch on stdin, and the patch contains the
# token — which rules out -p "$patch", because arguments are visible to every
# process on the machine. So the patch goes into a private file inside the VM and
# kubectl reads it with --patch-file.
VM_PATCH=/tmp/.dune-token-patch.json
cleanup() { colima ssh --profile "$PROFILE" -- sudo rm -f "$VM_PATCH" </dev/null 2>/dev/null || true; }
trap cleanup EXIT INT TERM

patch_via_file() {  # patch_via_file <type> <kind> <name>  <<< patch json
    colima ssh --profile "$PROFILE" -- \
        sudo sh -c "umask 077; cat > $VM_PATCH" || return 1
    k patch "$2" "$3" -n "$NS" --type="$1" --patch-file "$VM_PATCH" >/dev/null || return 1
    cleanup
}

# --- read the token, never via argv (the process list is world readable) ------
if [ -n "$TOKEN_FILE" ]; then
    [ -f "$TOKEN_FILE" ] || die "token file not found: $TOKEN_FILE"
    perms="$(stat -f '%Lp' "$TOKEN_FILE")"
    case "$perms" in 600|400) ;; *) printf 'warning: %s has mode %s — chmod 600 it\n' "$TOKEN_FILE" "$perms" >&2 ;; esac
    TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")"
else
    printf 'Self-hosting token (input hidden): ' >&2
    IFS= read -r -s TOKEN < /dev/tty
    printf '\n' >&2
fi
[ -n "$TOKEN" ] || die "empty token"

# --- validate before touching anything ----------------------------------------
# A wrong token here is worse than no token: the battlegroup name is derived from
# the HostId, so a token from a different account can never authorise this world.
TOKEN_HOSTID="$(printf '%s' "$TOKEN" | python3 -c '
import base64, json, sys
tok = sys.stdin.read().strip()
parts = tok.split(".")
if len(parts) != 3:
    sys.exit("not a JWT (expected three dot-separated parts)")
seg = parts[1] + "=" * (-len(parts[1]) % 4)
try:
    payload = json.loads(base64.urlsafe_b64decode(seg))
except Exception as exc:
    sys.exit(f"could not decode the JWT payload: {exc}")
host = payload.get("HostId")
if not host:
    sys.exit("no HostId in the token payload")
print(host)
' 2>&1)" || die "$TOKEN_HOSTID"

NS="$(k get ns -o name 2>/dev/null | sed 's|namespace/||' | grep '^funcom-seabass-' | head -1 | tr -d '\r')"
[ -n "$NS" ] || die "no funcom-seabass-* namespace found — is the cluster up?"
BG="${NS#funcom-seabass-}"

# sh-<hostid lowercased>-<suffix>
EXPECT="sh-$(printf '%s' "$TOKEN_HOSTID" | tr '[:upper:]' '[:lower:]')-"
case "$BG" in
    "$EXPECT"*) ;;
    *) die "this token belongs to HostId $TOKEN_HOSTID, so its battlegroups are named
   ${EXPECT}<suffix> — but the world here is $BG.
   A token from a different Funcom account cannot authorise this world. Either
   use the right token, or rebuild the world with this one:
     ./scripts/dune-bootstrap.sh world" ;;
esac

printf 'battlegroup %s (HostId %s)\n' "$BG" "$TOKEN_HOSTID"

# --- patch the Secret ---------------------------------------------------------
SECRET="$(k get secret -n "$NS" -o json 2>/dev/null | python3 -c '
import json, sys
for item in json.load(sys.stdin).get("items", []):
    if "FuncomLiveServices__ServiceAuthToken" in (item.get("data") or {}):
        print(item["metadata"]["name"]); break
' | tr -d '\r')"

if [ -n "$SECRET" ]; then
    B64="$(printf '%s' "$TOKEN" | base64 | tr -d '\n')"
    printf '{"data":{"FuncomLiveServices__ServiceAuthToken":"%s"}}' "$B64" \
        | patch_via_file merge secret "$SECRET" \
        || die "could not patch secret $SECRET"
    printf '  secret %s updated\n' "$SECRET"
else
    printf '  no gateway secret found — skipping\n'
fi

# --- patch every copy in the CR ----------------------------------------------
# Read the CR on stdin and emit a JSON patch. Neither the old nor the new token
# is ever passed as an argument.
PATCH="$(k get battlegroup "$BG" -n "$NS" -o json | TOKEN="$TOKEN" python3 -c '
import base64, json, os, re, sys
doc = json.load(sys.stdin)
new = os.environ["TOKEN"]
ops = []

# Match the JWT itself rather than a ServiceAuthToken= prefix. The prefix form is
# what the server sets use in their launch arguments, but the director, gateway
# and text router receive the same token as a bare environment variable value —
# an earlier version keyed on the prefix, silently missed those three, and left
# them authenticating with a revoked token while claiming success.
JWT = re.compile(r"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")

def is_fls_token(tok):
    # Only touch Funcom tokens. Anything else that happens to look like a JWT —
    # a Kubernetes service account token, say — must be left alone.
    try:
        seg = tok.split(".")[1]
        seg += "=" * (-len(seg) % 4)
        return "HostId" in json.loads(base64.urlsafe_b64decode(seg))
    except Exception:
        return False

def esc(p):
    return str(p).replace("~", "~0").replace("/", "~1")

def walk(node, path):
    if isinstance(node, dict):
        for key, value in node.items():
            walk(value, path + [key])
    elif isinstance(node, list):
        for i, value in enumerate(node):
            walk(value, path + [str(i)])
    elif isinstance(node, str) and "eyJ" in node:
        replaced = JWT.sub(lambda m: new if is_fls_token(m.group(0)) else m.group(0), node)
        if replaced != node:
            ops.append({"op": "replace",
                        "path": "/" + "/".join(esc(p) for p in path),
                        "value": replaced})

walk(doc, [])
print(json.dumps(ops))
')"

COUNT="$(printf '%s' "$PATCH" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
if [ "$COUNT" = "0" ]; then
    printf '  no token references in the CR — nothing to patch\n'
else
    printf '%s' "$PATCH" | patch_via_file json battlegroup "$BG" \
        || die "could not patch the battlegroup CR"
    printf '  %s launch arguments in the CR updated\n' "$COUNT"
fi

# --- verify, because reporting success without looking is how we got here -----
# Sweep every Funcom token in the whole namespace, not just the places we
# expected to find them, and report where any survivor sits.
STALE="$(k get battlegroup,secret -n "$NS" -o json 2>/dev/null | TOKEN="$TOKEN" python3 -c '
import base64, json, os, re, sys
new = os.environ["TOKEN"]
doc = json.load(sys.stdin)
JWT = re.compile(r"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")
bad = set()

def check(tok, where):
    try:
        seg = tok.split(".")[1]; seg += "=" * (-len(seg) % 4)
        if "HostId" not in json.loads(base64.urlsafe_b64decode(seg)):
            return
    except Exception:
        return
    if tok != new:
        bad.add(where)

for item in doc.get("items", []):
    kind = item.get("kind", "?")
    name = item.get("metadata", {}).get("name", "?")
    where = kind + "/" + name
    for tok in JWT.findall(json.dumps(item)):
        check(tok, where)
    for key, value in (item.get("data") or {}).items():
        try:
            decoded = base64.b64decode(value).decode()
        except Exception:
            continue
        for tok in JWT.findall(decoded):
            check(tok, f"{where}:{key}")

print(" ".join(sorted(bad)))
')"
[ -z "$STALE" ] || die "a stale token survives in: $STALE
   The patch did not apply everywhere. Nothing was restarted."
printf '  verified: every Funcom token in the namespace is the new one\n'

# --- restart what actually reads it -------------------------------------------
if [ "$RESTART" = "1" ]; then
    # Funcom labels these with `role`, not with the app.kubernetes.io/* set.
    # A selector that matches nothing deletes nothing and reports success, which
    # leaves the old token running in memory while every file on disk looks right.
    printf '  restarting the workloads that read the token\n'
    BEFORE="$(k get pods -n "$NS" -l 'role in (igw-battlegroup-director,igw-server-gateway,igw-server,igw-text-router)' --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    [ "$BEFORE" -gt 0 ] || die "no pods matched the restart selector — labels may have changed.
   Check with: colima ssh -- sudo k3s kubectl get pods -n $NS --show-labels"
    k delete pod -n "$NS" \
        -l 'role in (igw-battlegroup-director,igw-server-gateway,igw-server,igw-text-router)' \
        >/dev/null 2>&1 || true
    printf '  %s pod(s) restarted\n' "$BEFORE"
    printf '\nDone. Give it a minute, then check that the heartbeat is accepted again:\n'
    printf '  ./scripts/dune-status.sh\n'
    printf '  colima ssh -- sudo k3s kubectl logs -n %s -l app.kubernetes.io/component=battlegroup-director --tail=20 | grep -i heartbeat\n' "$NS"
else
    printf '\nDone. Not restarted — the pods keep using the old token until they are.\n'
fi
