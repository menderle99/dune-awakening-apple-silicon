#!/bin/bash
# Status overview for a self-hosted Dune: Awakening battlegroup running in a
# colima VM. Namespace and battlegroup name are auto-detected, so this works on
# any host without editing.
#
#   ./dune-status.sh          overview
#   ./dune-status.sh log      last 40 lines of the Hagga Basin server log
#   ./dune-status.sh watch    refresh every 15s

set -u

K="colima ssh -- sudo k3s kubectl"

NS=$($K get ns -o name 2>/dev/null | sed 's|namespace/||' | grep '^funcom-seabass-' | head -1)
if [ -z "$NS" ]; then
    echo "No funcom-seabass-* namespace found. Is the cluster up? (colima status)" >&2
    exit 1
fi
BG=${NS#funcom-seabass-}
DB="${BG}-db-dbdepl-sts-0"

status() {
    echo "═══ Battlegroup ═══"
    $K get battlegroup -n "$NS" 2>/dev/null | tail -2

    echo
    echo "═══ Game servers (farm_state) ═══"
    echo "  ready+alive = selectable in the client"
    $K exec -n "$NS" "$DB" -- psql -U postgres -p 15432 -d dune \
        -c "SELECT map, ready, alive, game_addr, game_port, connected_players FROM dune.farm_state ORDER BY map;" 2>/dev/null

    echo "═══ Pods ═══"
    $K get pods -n "$NS" 2>/dev/null | grep -E "NAME|sg-|bgd|sgw|mq-|db-dbdepl-sts"

    echo
    echo "═══ ServerSets ═══"
    $K get serverset -n "$NS" --no-headers 2>/dev/null | awk '$3>0 {printf "  %-50s %s\n", $1, $2}'
}

case "${1:-}" in
    log)
        POD=$($K get pods -n "$NS" --no-headers 2>/dev/null | grep sg-survival | awk '{print $1}')
        [ -z "$POD" ] && { echo "No sg-survival pod found." >&2; exit 1; }
        $K logs -n "$NS" "$POD" --tail=40 2>&1 | grep -avE "^\s*$|Malloc Size"
        ;;
    watch)
        while true; do clear; date; echo; status; sleep 15; done
        ;;
    *)
        status
        ;;
esac
