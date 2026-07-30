# Dune: Awakening server on a Mac

TL;DR: I have a gaming PC with 64 GB of RAM, and I wasn't sure it could host the server and run the
client on my 4K TV at settings I actually want to play at. But there was a perfectly good MacBook
sitting on the desk doing nothing. So I thought: server on the Mac, play on the PC?

In the end, after fixing one byte in the server binary it runs fine — a player can connect, spawn,
craft, and get eaten by a sandworm, all smooth.

This is a research result rather than a supported deployment. If you have spare x86-64 hardware,
use it: it's simpler and nobody has to patch anything. But if you have a Mac and a reason, this
works.

## Requirements

| | |
|---|---|
| **Mac** | Any Apple Silicon. Tested on an M5 Max with 128 GB, but the chip generation genuinely does not matter — an M1 Max should behave identically. Nobody has confirmed that yet, so if you try it on an older chip, please open an issue either way. |
| **macOS 26 or newer** | Not negotiable. Rosetta *for Linux* only gained AVX2 in macOS 26, and the server needs it — on macOS 15 it dies with `SIGILL` at startup. (Confusingly, Rosetta 2 for ordinary Mac apps has had AVX2 since macOS 15.0. Different translator, different timeline.) |
| **48 GB RAM, ideally 64** | The real constraint. Hagga Basin alone sits at ~11 GiB doing nothing, and the VM wants 32 GiB. That rules out every 8/16/24 GB Mac, and the 32 GB Pro models. |
| **~60 GB disk** | Mostly the 4.2 GB server image and the VM. |
| **[colima](https://github.com/abiosoft/colima) and the docker CLI** | `brew install colima docker` |
| **A Funcom self-hosting token** | From [account.duneawakening.com](https://account.duneawakening.com) → Self-Hosting. You do **not** need to own the game to download the server. |

Performance is not the problem people expect it to be. On this hardware the translated code runs
within about 10% of native — that is 90–100% of native speed, not a tenth of it. Details and
numbers in [docs/diagnosis.md](docs/diagnosis.md#this-is-translation-not-emulation).

## Install

One command builds everything: the VM, the Steam download, k3s, the operators, the fixes, the world
and the port forwarding. Budget about 40 minutes, most of it downloading.

```bash
git clone https://github.com/menderle99/dune-awakening-apple-silicon.git
cd dune-awakening-apple-silicon
./scripts/dune-bootstrap.sh
```

It asks for your token partway through — grab it from
[account.duneawakening.com](https://account.duneawakening.com) first, and paste it when prompted.
The input is hidden and never lands in your shell history. If you would rather keep it in a file:

```bash
nano ~/.dune-fls-token          # paste, then Ctrl-O, Enter, Ctrl-X
chmod 600 ~/.dune-fls-token
./scripts/dune-bootstrap.sh --token-file ~/.dune-fls-token
```

Near the end it will ask for your macOS password once. That step sets up port forwarding from the
Mac into the VM, which is the only thing that needs root on the Mac itself.

When it finishes, the server appears in the game's **Experimental** tab in the server browser.
There is no connect-by-IP — the server registers itself with Funcom, and clients find it there.

Only machines on your own network can join, because Funcom is told your Mac's LAN address. Letting
friends in from outside means forwarding UDP 7777–7810 and TCP 31982 on your router and pointing
the server at your public address with `--lan-ip`.

## Commands I used during debugging

```bash
./scripts/dune-status.sh          # is it up? are both maps joinable?
./scripts/dune-status.sh log      # the Hagga Basin server log
./scripts/dune-status.sh watch    # refresh every 15s
```

The line that matters in the status output is `ready` and `alive` for both maps. That is what
decides whether a map can be selected in the client.

```bash
./scripts/dune-bootstrap.sh network   # after every VM restart — forwarding is not persistent
./scripts/dune-patch.sh               # the old one-byte patch — superseded, see below
make -C scripts/atomic-emulation prove   # show what the byte patch costs, and that the handler fixes it
./scripts/dune-set-token.sh           # when the token expires or you rotate it
./scripts/dune-teardown.sh            # remove everything (keeps the download)
```

Funcom's own lifecycle tool works too, once the cluster is up — start, stop, backups, updates:

```bash
colima ssh -- bash ~/dune-depot/linux-depot/scripts/battlegroup.sh
```

### Settings that appear not to work

Some settings have to be present on the **client** as well, not just the server. Inventory capacity
is the clearest example: set it only on the server and the database dutifully records the new
limit, the server reports it, and the game still stops you at the default. Verified the hard way —
the row said 875, the player could carry 175.

Add the same keys to `%LOCALAPPDATA%\DuneSandbox\Saved\Config\Windows\Game.ini` on the machine
you play on:

```ini
[/Script/DuneSandbox.InventorySystemSettings]
PlayerInventoryStartingVolumeCapacity=875.000000
PlayerInventoryStartingSize=100

[/Script/DuneSandbox.BuildingSettings]
m_MaxNumLandclaimSegments=12
m_bBuildingRestrictionLimitsEnabled=False
```

Known to need both sides: inventory capacity and the building/landclaim limits. Loot-on-death and
the Coriolis settings appear to be server-only. There is no list from Funcom, and nothing in any log
tells you which is which — if a setting has no effect, try it on the client before assuming the
server is broken.

### NPCs jump forward once a second and wander out of their camps

**This is the emulation layer.** An earlier version of this README claimed the opposite — that the
bug was a content regression and not Mac-specific. That was wrong, and the section below explains
both the correct answer and why the earlier evidence was misleading. On build `2051294-0-shipping`
(1.4.10.4) enemies get launched forward roughly once per second, leave their camps, and end up far
out in the desert. The server log fills up with:

```
LogBTTask_RunGASAbility: Warning: TryActivateAbility: Failed to find GameplayAbilitySpecHandle
  for /Game/Dune/GadgetsAbilities/SuspensorJump/GA_SuspensorJump_C
```

That warning is a symptom. The jump comes from the anti-stuck system: `BTService_CheckIsStuck`
runs every second in `BT_SoldierBase` and asks the navigation component whether the pawn stands on
a valid nav grid cell — it does **not** measure movement. On failure it sets `IsStuck`, and the
stuck branch (which outranks combat) runs `BT_JumpToNavigable`: first `GA_SuspensorJump`, which can
never be granted for these NPC types, then the fallback `LaunchCharacter(forward, Z=400)`. That is
the visible jump. The tree clears the flag, the service re-raises it a second later, forever.

You can switch the whole loop off. Add to `Saved/UserSettings/UserEngine.ini`:

```ini
[ConsoleVariables]
Ai.Dune.CheckIsStuck=0
```

Restart the game server afterwards (`./dune-ctl.sh restart-hagga` in my setup) — there is no hot
reload for this.

**Know the trade-off before you do it.** The jumping stops, but the NPCs then do not move at all:
they stand still and shoot, and only dodging still works. The stuck check was not lying — those
NPCs genuinely cannot path. Turning it off silences the alarm, not the fault. For quiet PvE
building that is a clear improvement; for anything that needs patrolling or moving enemies it is
not a fix.

To see what the navigation subsystem is actually doing, you need two more lines — all of its
messages are `Display` on a category that defaults to `Warning`, so by default you see nothing:

```ini
[ConsoleVariables]
Ai.Dune.debug.bPrintNavBuildMessage=1

[Core.Log]
DuneAI=Verbose
```

#### It is Rosetta. Here is the control matrix that shows it

The behaviour tree only ticks when a player makes the NPCs relevant. Before anyone logs in the log
is silent — I measured it: first login at log line 4376, first `GA_SuspensorJump` warning at line
4408. **Any comparison based on boot logs alone therefore proves nothing**, which is exactly the
mistake the previous version of this section made: it compared two idle servers, found identical
error counts (including a satisfying "exactly 1967 times on both platforms"), and concluded the
runtime was innocent. Those counts are real, but they are properties of map loading, not of the
navigation the NPCs need.

With a player actually logged in, four runs separate the variables cleanly:

| Run | Platform | One-byte atomics patch | Config | NPCs |
|---|---|---|---|---|
| our k3s stack | Rosetta | yes (required, else SIGBUS) | ours | **jump** |
| Red-Blink docker stack | Rosetta | yes (required) | Red-Blink's | **jump** |
| Red-Blink docker stack | native x86 | no (stock binary) | Red-Blink's | walk normally |
| Red-Blink docker stack | native x86 | **yes** | Red-Blink's | **walk normally** |

The third run clears our own orchestration; the fourth clears the one-byte patch, which until then
was the only binary difference between a healthy and a broken server. What remains is the
translation layer.

#### What has been ruled out, and how

- **Server files / build** — the bug reproduces with a completely independent stack on the same
  Steam manifest, and disappears on native x86 with that same stack.
- **Rosetta's arithmetic** — two differential test binaries, built with `zig cc -target
  x86_64-linux-musl -static` and run bit-for-bit against native x86: SSE/AVX2 min/max NaN and
  signed-zero semantics, float→int conversion overflow (x86 returns `0x80000000`, ARM saturates),
  `dpps` summation order, `ptest`, `blendv`, all four rounding modes, variable shifts with
  out-of-range counts, denormals and MXCSR. **Bit-identical in every case.** The only divergence is
  `vrsqrtps`/`vrcpps` by ~1 ULP, which the x86 spec explicitly permits and which the navigation
  code does not use.
- **Unaligned atomics** — the known Rosetta defect, and the reason the one-byte patch exists at
  all, is not involved in this path: the stuck check contains exactly two atomic instructions, both
  a 4-byte-aligned refcount.
- **AI budgeting and frame starvation** — `Ai.Dune.EnableBudgetingSystem` is off by default;
  lifting the server's 20 FPS cap at runtime (`t.MaxFPS 0`) made the jump rate go *up* from 250 to
  350 per minute, and multiplying Mercuna's per-frame job budgets by eight changed nothing.
- **Replication** — the NPCs hop hundreds of metres out of their camps and then aggro and shoot at
  the player from there, so server and client agree on their positions.
- **Endless nav rebuilds** — the rebuild rate is zero once the map has settled.

#### Where the fault actually sits

`UBTService_CheckIsStuck::TickNode` (module offset `0xcaa3a00`, confirmed through the vtable
relocation) does not contain the interesting logic. What earlier analysis took for four Mercuna
checks there is the generic UE5 `Cast<T>()`/`IsValid()` idiom, a byte pattern that occurs dozens of
times in the binary. The real checks live one level down, in the Mercuna function at `0xbbf1210`:

1. `0xbbf12ff` — is there a native nav-graph instance?
2. `0xbbf131c` — handle tag against vtable `+0x980` (this is a compile-time constant, not the
   "generation counter" earlier notes assumed)
3. `0xbbf1324`–`0xbbf13b1` — TSet lookup of the handle
4. `0xbbf14e0` — the native grid query through vtable `+0x298`

All three failure exits write the same zero, and only then does `TickNode` set blackboard key
`0x1e` (`IsStuck`). There are no float→int conversions anywhere in that path, which is consistent
with the differential tests. By elimination the likely failure is step 1 — **no native ground nav
graph exists** — which also explains why the NPCs do not move at all once the stuck check is
disabled, and why `Navmesh was rebuilt ... bSuccess: 1` was never worth anything: it reports a
different layer than the one the query needs.

Mercuna's own diagnostics cannot help here. Every `mer.*` console command is compiled out of the
shipping server (`mer.Grid.SaveOBJ`, `mer.Grid.Rebuild`, `mer.Logging.*` all answer "Command not
recognized"); only the CVars survive, and `Mercuna_*.log` stays at its 204-byte banner even at
verbose level. The banner is still worth reading — it identifies the middleware as Mercuna 3.2.1,
Release, built with `MER_NO_ASSERT MER_USE_SSE MER_USE_SSE4` on UE 5.2.1.

**Status: not fixed.** `Ai.Dune.CheckIsStuck=0` remains a symptom switch, not a repair.

### When the server vanishes from the browser

Almost always the token. This failure is genuinely deceptive: everything stays green — all pods
Running, both maps `ready` and `alive` — and the server simply isn't listed. The only evidence is
in the director's log:

```
403 ACCESS_DENIED — Could not find service authorization information for Battlegroup
```

Fix it with `./scripts/dune-set-token.sh`. If it's not that, check that the address in
`dune-status.sh` is the one clients can actually reach, and that phase 9 has run since the last VM
restart.

## What had to be changed, in short

Four things stood between "download the server" and "it runs on a Mac":

**An atomic instruction Rosetta cannot execute.** Rosetta for Linux raises `SIGBUS` when a
lock-prefixed read-modify-write straddles a 16-byte boundary, and Unreal's replication code does
exactly that when it marks a property dirty. Hagga Basin died at the same instruction every single
time, about 50 ms after startup finished. Rosetta 2 on macOS survives the same instruction because
the kernel emulates it; a Linux guest has nothing equivalent.

The obvious fix — overwrite the `lock` prefix with a no-op — works and is one byte, but it is
wrong: it does not skip the *fault*, it skips the *atomicity*. Measured on the real server image,
eight threads incrementing the same counter 100,000 times each landed at 195,046 of 800,000. Three
quarters of the increments vanished, and with them the property updates they were supposed to mark.

[`scripts/atomic-emulation/`](scripts/atomic-emulation/) does it properly instead: an `LD_PRELOAD`
library catches the `SIGBUS`, decodes the instruction, performs the increment under a lock, sets the
arithmetic flags, advances `RIP` and resumes. Same eight-thread test: exactly 800,000. The server
runs on its **unmodified** binary and does not crash. `make prove` runs both halves of that
comparison.

Two details that cost time. Unreal installs its own `SIGBUS` handler during startup and would have
displaced ours, so the library interposes `sigaction` and keeps itself installed while remembering
the engine's handler as a fallback. And anything the decoder does not recognise with certainty —
including any address that does not match `si_addr` exactly — is chained to that fallback rather
than guessed at; a mis-decoded fault would corrupt state silently.

**The operators had to be rebuilt.** Funcom ships the server as four Kubernetes operators, but the
Linux depot contains only their images — the manifests that install them are baked into a Windows
disk image. They are written from scratch in [`manifests/`](manifests/), which is what removes the
Windows download, `qemu-img`, LVM and a very fiddly database replay from the process. Everything
else — the 26 CRDs, the world template, the lifecycle scripts — Funcom already ships, and this
repository uses theirs rather than reinventing it.

**Two components needed replacing.** RabbitMQ's Erlang JIT crashes under translation, so a native
ARM build is used with Funcom's certificates copied in. And a livelock in Funcom's own database
tooling had to be patched — one missing `await` that spins forever and eats all memory. That bug
is not Apple-specific: it's very likely the same hang Windows users report as *"stuck on run schema
migrations"*, where it's a race that usually wins. Under translation the timing shifts and it loses
every time.

**A handful of platform details.** Container images have to be relabelled as ARM or Kubernetes
hides them; .NET needs `DOTNET_EnableWriteXorExecute=0` or Rosetta's translator crashes on its JIT
output; and Funcom's 1 MB CRD cannot be installed with a plain `kubectl apply` at all.

The full diagnosis — including the two things I got confidently wrong before getting it right — is
in **[docs/diagnosis.md](docs/diagnosis.md)**.

## Scope and disclaimer

This repository contains documentation and scripts only. It does **not** contain, mirror, or
redistribute any Funcom binaries, container images, virtual disk images, or game content, and it
does not include Apple's Rosetta runtime.

Running a self-hosted world still requires everything it normally requires: a legitimate copy of
the server package from Steam, a Funcom account, and a valid token. The one-byte change is an error
correction applied by a lawful user to their own copy, on their own machine, to make software run
on hardware the vendor does not support. Nothing here circumvents a technical protection measure,
unlocks paid content, or bypasses authentication — the server talks to Funcom's backend exactly as
it normally does.

Whether you want to modify your own installation is your decision and your risk. This is not legal
advice.

## Related work

All x86-64, none covering ARM — and better starting points than this repository if you just want a
server running.

- [Official Funcom documentation](https://duneawakening.com/self-hosted-servers/) — Windows Pro + Hyper-V, the supported path.
- [benninger.ca — Dune server on Proxmox/KVM](https://benninger.ca/posts/dune-awakening-server-proxmox/) — boots Funcom's disk image under KVM. The closest relative to this work.
- [n0logic/dune-linux-tools](https://github.com/n0logic/dune-linux-tools) — bare-metal Debian + k3s.
- [snapetech/DuneAwakeningSelfHost](https://github.com/snapetech/DuneAwakeningSelfHost) — Docker Compose ops toolkit.
- [adainrivers/dune-dedicated-server-manager](https://github.com/adainrivers/dune-dedicated-server-manager) — admin GUI for a running server.
- [CubeCoders AMP guide](https://discourse.cubecoders.com/t/dune-awakening-server-guide/40200) — managed deployment without Hyper-V.