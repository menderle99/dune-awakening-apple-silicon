# Surviving restarts, crashes and your own forgetfulness

Stopping the VM broke this cluster four times, each time differently: the datastore rolled back and
namespaces vanished; CRDs disappeared while namespaces survived; containerd came back broken; and
finally k3s refused to trust its own API certificate. Every time the answer was "rebuild, takes
fifteen minutes". This document is what those failures actually were, and what now prevents them.

The design rule throughout: **nothing may depend on remembering to do something.** A safeguard that
needs you to check for a file before shutting the lid is not a safeguard.

## The data loss that a database dump does not prevent

Restoring `pg_dump` output into a rebuilt cluster looks like it works — the tables are all there —
and is nevertheless a real loss of progress. After one such restore the buildings existed as rows
but `buildings.owner_id` was `NULL`, the base was not shown as the player's, and a **new character
had to be created**.

The reason is that a character exists on exactly one server and is administered by Funcom, which is
why character transfer exists at all. It is bound to the **battlegroup ID** — and `world.sh`
generates a fresh one on every world creation:

```sh
G_WORLD_UNIQUE_NAME="sh-$G_FLS_PLAYER_ID-$(tr -dc 'a-z' < /dev/urandom | fold -w6 | head -n1)"
G_RMQ_SECRET=$(openssl rand 64 | base64 -w 0)
G_POSTGRES_PASS=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)
G_DUNE_PASS=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)
```

Only the FLS host ID is stable. A rebuild therefore always produces a new world identity, and the
old character is stranded against a battlegroup that no longer exists. **Back up the world identity
alongside the dump**, or accept that a rebuild costs the character. `dune-backup-auto.sh` writes
both.

## Why VM restarts broke the cluster

### 1. The apiserver advertised an address the VM does not own

We set `node-external-ip` to the Mac's LAN address, because that is what ends up in
`farm_state.game_addr` and therefore what game clients are told to connect to. k3s also used it as
the address the apiserver advertises **inside** the cluster, so `default/kubernetes` pointed at
`192.168.0.67:6443` — an address the VM does not have. Every pod that talks to the API then fails
with `dial tcp 10.43.0.1:443: i/o timeout`.

The symptom is deceptive: the four Funcom operators, `cert-manager-cainjector`,
`local-path-provisioner` and `metrics-server` go into CrashLoopBackOff, while the game's own pods
keep running happily. It looks exactly like a corrupted cluster.

Fix — separate the two roles in `/etc/rancher/k3s/config.yaml`:

```yaml
node-external-ip: 192.168.0.67   # what clients are told
advertise-address: 192.168.5.1   # what the cluster uses
node-ip: 192.168.5.1
```

One extra step on an already-broken cluster: k3s **adds** the correct address to the endpoint object
but does not remove the stale one, so half of all connections still fail. Delete it once and let it
be recreated:

```sh
kubectl delete endpoints kubernetes -n default
kubectl delete endpointslice -n default -l kubernetes.io/service-name=kubernetes
```

`dune-ctl.sh boot` now detects a foreign address in that endpoint and repairs it automatically.

### 2. The datastore was allowed to roll back

kine opens SQLite with `_synchronous=NORMAL`. In WAL mode that permits an already-acknowledged
commit to **roll back** after an unclean stop — no corruption, just silently older data. That is
precisely the "namespaces and CRDs are gone but the file is fine" failure.

Worse, `systemctl stop k3s` does **not** checkpoint the WAL. Measured: it stayed at exactly
18,428,792 bytes across a stop. A forced checkpoint turned it into 0 bytes with
`integrity_check: ok`:

```sh
python3 -c "import sqlite3;c=sqlite3.connect('/var/lib/rancher/k3s/server/db/state.db');\
print(c.execute('PRAGMA wal_checkpoint(TRUNCATE);').fetchone())"
```

(k3s' unit has `KillMode=process` and no `TimeoutStopSec`, and k3s exits immediately on a second
SIGTERM — so during a VM shutdown kine often never closes the database at all.)

Two fixes, and the second is the one that matters:

- a systemd unit inside the VM that checkpoints on shutdown, ordered `After=k3s.service` and
  `Before=shutdown.target`, so an orderly stop is always clean without anyone thinking about it;
- `_synchronous=FULL` via `datastore-endpoint`, so an **un**orderly stop cannot lose anything
  either:

```yaml
datastore-endpoint: "sqlite:///var/lib/rancher/k3s/server/db/state.db?_journal_mode=WAL&_synchronous=FULL&_busy_timeout=30000&_txlock=immediate"
```

Note that setting `datastore-endpoint` rules out a later automatic migration to embedded etcd.

If you ever do see `state.db-wal` and `state.db-shm` still present after stopping k3s, that is proof
the stop was unclean — SQLite removes them when the last connection closes.

### 3. `dynamic-cert.json`, the certificate error that is a known bug

`CA cert validation failed: x509: certificate signed by unknown authority`, repeating every two
seconds, is k3s issue #14220: `dynamic-cert.json` is written non-atomically (`O_TRUNC`, then the
JSON), so an interrupted write leaves a torn or empty file and dynamiclistener never heals it.

Repair without rebuilding — stop k3s, delete the file, start k3s. It is recreated from the
datastore. k3s 1.36.2 still carries the bug; **1.36.3 fixes it** with atomic writes, which makes the
upgrade worthwhile.

Diagnose before you act: if the file parses as JSON *and* its issuer matches
`server-ca.crt`, this is not your problem — a few of these lines during startup are normal noise.

### 4. Networking inside the VM does not survive a restart

iptables rules and routes live in the kernel, so a VM restart drops the DNAT rule and the return
route, and the server becomes unreachable from the LAN without anything looking broken. The pf rules
on the macOS side do persist, because they are referenced from `/etc/pf.conf`.

`dune-vm-network.service` in the VM reapplies both at boot.

## Backups that bound the damage

`dune-backup-auto.sh` runs from a launchd agent every 20 minutes and exits silently when the server
is not running. Each run:

- takes a `pg_dump`, then **verifies** it — size, gzip integrity, and the presence of the four
  tables the save actually hangs on (`buildings`, `building_instances`, `encrypted_accounts`,
  `encrypted_player_state`);
- writes the world identity to `world-identity/latest/` — battlegroup name, the battlegroup CR, the
  namespace secrets, and k3s' `token` plus `tls/`;
- prunes: everything from the last 24 hours, then one per day for 30 days.

`--status` shows how old the newest backup is.

One implementation note that cost an hour: do not verify dump contents with
`gunzip -c f | grep -q pattern` under `set -o pipefail`. `grep -q` exits at the first match, `gunzip`
dies of SIGPIPE, and the pipeline reports failure for tables that are perfectly present. Collect the
names in one pass instead:

```sh
copied="$(gunzip -c "$f" | sed -n 's/^COPY dune\.\([A-Za-z0-9_]*\) .*/\1/p' | sort -u)"
```

## What still needs a human

Sleep is not a data risk — memory is preserved, and a hard power cut is covered by
`_synchronous=FULL`. What a long sleep does break is every open connection (FLS heartbeat, RabbitMQ,
player sessions) and the guest clock. On a different network the Mac also has a different LAN
address, while the server keeps announcing the old one.

For travel, stop the server properly. It is one command and about two minutes to bring back.
