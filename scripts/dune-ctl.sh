#!/bin/bash
# Steuerung des selbstgehosteten Dune-Servers (colima-VM, k3s, Funcom-Operatoren).
#
#   ./dune-ctl.sh status          Kurzstatus (ausfuehrlich: ./dune-status.sh)
#   ./dune-ctl.sh restart-hagga   Nur Hagga Basin neu starten (~2 min)  <- nach Config-Aenderungen
#   ./dune-ctl.sh restart-all     Beide Gameserver neu starten
#   ./dune-ctl.sh backup          DB-Sicherung auf den Mac ziehen
#   ./dune-ctl.sh pause           Battlegroup anhalten, VM laeuft weiter (belegt ~20 GB RAM)
#   ./dune-ctl.sh resume          Battlegroup nach "pause" wieder hochfahren
#   ./dune-ctl.sh shutdown        Backup + Battlegroup anhalten + VM stoppen (0 RAM)
#   ./dune-ctl.sh boot            VM starten und pruefen, ob der Cluster den Stopp ueberlebt hat
#
# "shutdown" ist der Weg fuer laengere Pausen: die VM gibt belegten Speicher nicht
# zurueck, solange sie laeuft. Ein VM-Stopp kann den k3s-Cluster beschaedigen (dreimal
# erlebt: k3s-DB verworfen / CRDs weg / containerd kaputt) - deshalb wird vorher IMMER
# ein Backup auf den Mac geschrieben, und "boot" prueft den Zustand.

set -uo pipefail

BACKUP_DIR="$HOME/dune-backups"
K="colima ssh -- sudo k3s kubectl"

# Achtung: "cmd | grep -q" bricht unter "set -o pipefail" ab (SIGPIPE) - daher
# ueberall Ausgabe erst in eine Variable holen und dann pruefen.
vm_running() { local s; s="$(colima status 2>&1)"; case "$s" in *"colima is running"*) return 0;; *) return 1;; esac; }

find_ns() {  # Namespace der Battlegroup ermitteln (ueberlebt Neuaufbauten)
    $K get ns --no-headers 2>/dev/null | awk '/^funcom-seabass-/ {print $1; exit}'
}

find_bg() { echo "${1#funcom-seabass-}"; }

pod_of() {  # $1 = Namespace, $2 = sg-survival-1 | sg-overmap | db-dbdepl-sts
    $K get pods -n "$1" --no-headers 2>/dev/null | awk -v p="$2" '$1 ~ p {print $1; exit}'
}

wait_ready() {  # $1 = Namespace, $2 = Map-Name
    local db
    db="$(pod_of "$1" db-dbdepl-sts)"
    printf "  warte auf %s " "$2"
    local r
    for _ in $(seq 1 60); do
        r="$($K exec -n "$1" "$db" -- psql -U postgres -p 15432 -d dune \
             -tAc "SELECT ready AND alive FROM dune.farm_state WHERE map='$2';" 2>/dev/null | tr -d ' \r\n')"
        if [ "$r" = "t" ]; then
            echo " bereit."
            return 0
        fi
        printf "."
        sleep 10
    done
    echo " Zeitueberschreitung - bitte ./dune-status.sh pruefen."
    return 1
}

do_backup() {  # $1 = Namespace. Schreibt einen komprimierten Dump auf den MAC.
    local db out
    db="$(pod_of "$1" db-dbdepl-sts)"
    if [ -z "$db" ]; then
        echo "  FEHLER: kein Datenbank-Pod gefunden - Backup nicht moeglich." >&2
        return 1
    fi
    mkdir -p "$BACKUP_DIR"
    out="$BACKUP_DIR/dune-$(date +%Y%m%d-%H%M%S).sql.gz"
    echo "  sichere Datenbank nach $out"
    if ! $K exec -n "$1" "$db" -- sh -c \
            'pg_dump -U postgres -p 15432 --no-owner dune | gzip -c' 2>/dev/null > "$out"; then
        echo "  FEHLER beim Dump." >&2; rm -f "$out"; return 1
    fi
    # Plausibilitaet: ein echter Spielstand ist deutlich groesser als ein leerer Dump.
    local size
    size=$(stat -f%z "$out" 2>/dev/null || echo 0)
    if [ "$size" -lt 100000 ]; then
        echo "  FEHLER: Dump ist nur $size Bytes - das sieht nicht nach einem Spielstand aus." >&2
        return 1
    fi
    echo "  Backup ok ($(du -h "$out" | cut -f1))."
    ls -t "$BACKUP_DIR"/dune-*.sql.gz 2>/dev/null | tail -n +11 | xargs -r rm -f  # 10 behalten
    return 0
}

restart_pod() {  # $1 = Namespace, $2 = sg-survival-1|sg-overmap, $3 = Map-Name
    local pod
    pod="$(pod_of "$1" "$2-pod")"
    [ -z "$pod" ] && { echo "  kein laufender Pod fuer $2 gefunden."; return 1; }
    echo "  loesche $pod (Operator legt ihn sofort neu an)"
    $K delete pod -n "$1" "$pod" --wait=false >/dev/null 2>&1
    sleep 15
    wait_ready "$1" "$3"
}

# ---------------------------------------------------------------- Kommandos

CMD="${1:-status}"

if [ "$CMD" = "boot" ]; then
    if vm_running; then
        echo "VM laeuft bereits."
    else
        echo "Starte VM (colima):"
        colima start || exit 1
    fi
    NS="$(find_ns)"
    if [ -z "$NS" ]; then
        cat <<'EOF'
  Der Cluster hat den VM-Stopp NICHT ueberlebt (kein funcom-seabass-Namespace).
  Neuaufbau noetig - im Repo:
      cd ~/privat/games/dune-awakening-apple-silicon
      ./scripts/dune-bootstrap.sh --token-file <datei>
  Danach den letzten Dump aus ~/dune-backups zurueckspielen.
EOF
        exit 1
    fi
    echo "Cluster intakt ($NS). Fahre Battlegroup hoch:"
    $K patch battlegroup -n "$NS" "$(find_bg "$NS")" --type=merge -p '{"spec":{"stop":false}}' >/dev/null
    wait_ready "$NS" Survival_1
    exit $?
fi

if ! vm_running; then
    echo "Die VM laeuft nicht. Zum Hochfahren:  ./dune-ctl.sh boot"
    exit 1
fi

NS="$(find_ns)"
[ -z "$NS" ] && { echo "Kein funcom-seabass-Namespace gefunden - Cluster kaputt oder nicht aufgebaut." >&2; exit 1; }
BG="$(find_bg "$NS")"

case "$CMD" in
    status)
        $K get battlegroup -n "$NS" 2>/dev/null | tail -2
        $K exec -n "$NS" "$(pod_of "$NS" db-dbdepl-sts)" -- psql -U postgres -p 15432 -d dune \
            -c "SELECT map, ready, alive, connected_players FROM dune.farm_state ORDER BY map;" 2>/dev/null
        ;;
    restart-hagga)
        echo "Starte Hagga Basin neu:"; restart_pod "$NS" sg-survival-1 Survival_1 ;;
    restart-all)
        echo "Starte beide Gameserver neu:"
        restart_pod "$NS" sg-overmap Overmap; restart_pod "$NS" sg-survival-1 Survival_1 ;;
    backup)
        echo "Sicherung:"; do_backup "$NS" ;;
    pause)
        echo "Halte Battlegroup an (Spieler fliegen raus):"
        $K patch battlegroup -n "$NS" "$BG" --type=merge -p '{"spec":{"stop":true}}' >/dev/null
        echo "  angehalten. Die VM laeuft weiter und belegt weiter RAM."
        echo "  Fuer echtes Freigeben:  ./dune-ctl.sh shutdown" ;;
    resume)
        echo "Fahre Battlegroup hoch:"
        $K patch battlegroup -n "$NS" "$BG" --type=merge -p '{"spec":{"stop":false}}' >/dev/null
        wait_ready "$NS" Survival_1 ;;
    shutdown)
        echo "Fahre alles herunter:"
        if ! do_backup "$NS"; then
            echo "  ABBRUCH: ohne gueltiges Backup wird die VM nicht gestoppt." >&2
            echo "  (Ein VM-Stopp kann den Cluster beschaedigen - der Spielstand haengt am Backup.)" >&2
            exit 1
        fi
        echo "  halte Battlegroup an"
        $K patch battlegroup -n "$NS" "$BG" --type=merge -p '{"spec":{"stop":true}}' >/dev/null
        sleep 20
        echo "  stoppe VM"
        colima stop
        echo
        echo "Fertig - die VM belegt jetzt keinen Speicher mehr."
        echo "Wieder hochfahren mit:  ./dune-ctl.sh boot" ;;
    *)
        sed -n '2,20p' "$0" ;;
esac
