# Dune: Awakening self-hosted server on Apple Silicon

Running Funcom's self-hosted server under **Rosetta for Linux** on an Apple Silicon Mac —
including the diagnosis of a Rosetta unaligned-atomics fault and the one-byte compatibility
fix that makes the Hagga Basin map boot.

As far as we could find, this is the first public documentation of a Dune: Awakening server
running on ARM. Every existing guide assumes x86-64. Counter-evidence is welcome — open an issue.

**Status:** working. Both maps report `ready` and `alive`, a player connected, spawned, played and
logged out normally, and the world server ran without a restart. This is a research result, not a
supported deployment. If you just want to play, host it on x86-64 — it is faster, simpler, and
nobody has to patch anything.

## Scope and disclaimer

This repository contains documentation and scripts only. It does **not** contain, mirror, or
redistribute any Funcom binaries, container images, virtual disk images, or game content, and it
does not include Apple's Rosetta runtime.

Running a self-hosted world still requires everything it normally requires: a legitimate copy of
the server package obtained through Steam, a Funcom account, and a valid authorisation token. The
one-byte change described here is an error correction applied by a lawful user to their own copy,
on their own machine, to make software run on hardware the vendor does not support. Nothing here
circumvents a technical protection measure, unlocks paid content, or bypasses authentication —
the server still talks to Funcom's backend exactly as it normally does.

Whether you want to modify your own installation is your decision and your risk. This is not
legal advice.

---

## The general finding, in one paragraph

**Rosetta for Linux raises `SIGBUS` on unaligned atomic instructions. Rosetta 2 on macOS does not.**

An x86-64 `lock`-prefixed read-modify-write whose operand straddles a 16-byte boundary is legal
and unremarkable on real x86 hardware. Rosetta translates it into an ARM atomic (`ldadd` and
friends), and those *require* natural alignment. On macOS the XNU kernel catches the resulting
fault and emulates the instruction, so the process never notices — [documented experimentally by
lewurm][lewurm], who found unaligned `lock xaddl` running fine under Rosetta 2. Inside a Linux
guest there is no such emulation: the Linux kernel has no equivalent, and the patch that would
add one ([`PR_ARM64_UNALIGN_ATOMIC_EMULATE`][rfc], RFC, November 2025) is not merged. The same
translated instruction that survives on macOS therefore kills the process on Linux.

This is not Dune-specific. It applies to any x86-64 Linux binary running under Rosetta, and it is
most likely to bite large C++ codebases with hand-rolled lock-free counters — game engines, JVMs,
databases. If you have a `SIGBUS` under Rosetta for Linux and the fault address is not a multiple
of the access size, this is very probably your bug.

[lewurm]: https://gist.github.com/lewurm/527dd29aec1bd6103548d505146f3c98
[rfc]: https://lkml.iu.edu/hypermail/linux/kernel/2511.2/01679.html

## The case study: why Hagga Basin would not boot

The small map (Overmap) ran fine. The large one (`Survival_1`, Hagga Basin) died every single
time, roughly 50 ms after the log line `Server farm is READY`, with `SIGBUS` and a `Signal 7`.

### 1. The clue nobody looks at: the fault address

Eight crashes, eight different fault addresses — stack ASLR moves them each run. But:

| crash | `si_addr` | mod 16 | mod 64 |
|---|---|---|---|
| 1 | `0x7ffe9eee6aee` | 14 | 46 |
| 2 | `0x7ffe97d4875e` | 14 | 30 |
| 3 | `0x7ffdfd626aee` | 14 | 46 |
| … | … | **14** | 46 / 30 / 14 |

Every address sits exactly 14 bytes into a 16-byte line. A 4-byte access at offset 14 spans bytes
14–17 and crosses the boundary. Note what it does *not* do: it never crosses a 64-byte cacheline.
So this is **not** a "split lock", and on real x86 the access costs nothing at all — the 16-byte
granularity is a property of the emulation, not of x86. Getting this terminology right matters,
because "split lock" sends you looking for a performance problem that isn't there.

### 2. The instruction

The binary is stripped (no `.symtab`; `.dynsym` holds only third-party exports), so this came from
disassembly. At module offset `0x9fe1f19`:

```
9fe1f00:  55                 pushq  %rbp
9fe1f01:  48 89 e5           movq   %rsp, %rbp
9fe1f04:  f0 ff 47 0c        lock incl 0xc(%rdi)         ; counter at obj+0xc
9fe1f08:  48 8b 47 68        movq   0x68(%rdi), %rax     ; external buffer pointer
9fe1f0c:  48 83 c7 28        addq   $0x28, %rdi          ; inline buffer at obj+0x28
9fe1f10:  48 85 c0           testq  %rax, %rax
9fe1f13:  48 0f 45 f8        cmovneq %rax, %rdi          ; base = external ?: inline
9fe1f17:  89 f0              movl   %esi, %eax           ; eax = RepIndex
9fe1f19:  f0 ff 04 47        lock incl (%rdi,%rax,2)     ; <<< FAULT
9fe1f1d:  5d                 popq   %rbp
9fe1f1e:  c3                 retq
```

A **4-byte** atomic increment into an array with a **2-byte** stride. Whenever the base is
16-byte aligned, the operand lands at `base + 2*index`, and it crosses a 16-byte boundary exactly
when `2*index ≡ 14 (mod 16)` — that is, when `index ≡ 7 (mod 8)`.

### 3. Which index, and who calls it

The crash stack is identical in all eight crashes, down to the frame:

```
0x9fe1f18 → 0xa45ff81 → 0xa460c95 → 0xa460761 → 0x12305d25 → … → __libc_start_main
```

Disassembling those callers gives the path, and the last two edges go through virtual dispatch —
they are not statically resolvable, they are *proven by the runtime stack*:

```
AActor::InitializeComponents
  → UAbilitySystemComponent::InitializeComponent
    → InitAbilityActorInfo(Owner, Owner)
      → SetOwnerActor(Owner)
        → MARK_PROPERTY_DIRTY(UAbilitySystemComponent, OwnerActor)
          → MarkPropertyDirty(RepIndex)      ← lock incl (%rdi,%rax,2)
```

That is Unreal Engine 5's push-model replication dirty tracking. And `SetOwnerActor` puts the
index in the instruction stream as a literal, six bytes before the call:

```
a45ff7a:  be 07 00 00 00     movl   $0x7, %esi        ; RepIndex 7 = OwnerActor
a45ff7f:  ff 51 10           callq  *0x10(%rcx)
```

`7 ≡ 7 (mod 8)`. The map that spawns actors with replicated ability-system components at startup
hits it; the small map does not. That is the entire difference between the two servers.

### 4. The fix

One byte. Replace the `lock` prefix with a `NOP`:

```
offset 0x9fe1f19 (= 167649049 decimal)
  f0 ff 04 47      lock incl (%rdi,%rax,2)
  90 ff 04 47      nop; incl (%rdi,%rax,2)
```

Same length, so nothing shifts. The increment still happens; it is simply no longer atomic. For a
dirty-tracking counter on a server with a handful of players, a lost increment is a
non-event — at worst a replication update is deferred by a frame. Do not reach for this
transformation on a *reference* count, where a lost decrement is a use-after-free.

The patch covers every `RepIndex`, including 15 (the other value that crosses), because all the
property setters funnel through the same thunk into this one leaf function.

For the file offset to equal the module offset the first `PT_LOAD` must have `vaddr=0`, which it
does here — but only for that first `r-x` segment; later segments in this binary are shifted by
0x1000 and 0x2000. Do not generalise the equality.

### 5. What is still unfixed

Being honest about the boundaries of the result: this binary has **nine** `lock` instructions with
scale-2 indexed addressing. We patched the one that provably crashes. The other eight are the same
shape (`lock incl 0xNN(%rdi,%rcx,2)` with displacements 0x8c–0xac) and would fault for particular
index values — whether they ever receive one at runtime cannot be decided statically. We
deliberately did **not** pre-emptively patch them: their semantics are unknown, and silently
removing atomicity from something that turns out to be a refcount is far worse than a crash.

Provably safe: all 552 scale-4 and 50 scale-8 sites (their displacements are multiples of the
access size, so every access stays naturally aligned) and all RIP-relative sites. Not decidable
statically: 221 scale-1 sites.

If you hit another `SIGBUS` with a *different* fault address, read the top frame, disassemble that
offset, and you will very likely find the same instruction shape.

## What we got wrong on the way here

Two mistakes worth repeating, because both are easy to make and both looked convincing:

**A plausible story is not a diagnosis.** The first attempt concluded that a UE `ensure` fired and
the `SIGBUS` happened while the crash handler walked the stack — "Rosetta can't unwind translated
code, nothing to be done". It was wrong on both counts. There was no `ensure` in any of the eight
crash logs, and Breakpad collected a complete 22-frame stack every time. The theory came from a
single log where an unrelated `ensure` happened to appear just above the crash. Fresh data killed
it in minutes; the fix followed within the hour. Post-patch the server logs `ensure` failures
during normal operation and keeps running — they were never fatal.

**Do not count x86 instructions with `grep`.** We claimed the binary contained exactly *one*
scale-2 lock site. It contains nine. Two independently broken methods produced that number:
scanning for `0xf0` bytes finds matches inside displacements and operands (x86 has no instruction
alignment, so a byte scan cannot know where instructions begin — one of our "hits" was inside a
`leaq`), and grepping disassembly for `lock` fails because objdump prints the prefix on its own
line, *without* the operands — which are on the next line — while also matching symbol names like
`pthread_mutex_lock@plt`. Our headline figure of "398,877 lock instructions" was simply the line
count of a grep output file. The correct method is a linear-sweep disassembly that pairs each
`lock` line with the instruction line that follows it: 300,549 locked instructions, nine of them
scale-2.

## Two findings that are not Apple-specific

**A Funcom bug that also affects Windows hosts.** In the `db-utils` image,
`funcomdb/installation/api.py`, `__run_cmd` spins forever at EOF: `read()` returns `b''`
immediately, the loop never yields to the event loop, so `transport.get_returncode()` stays `None`
forever while every iteration registers another `asyncio.wait_for` timer until memory is gone. Add
one line before the `get_returncode()` call:

```python
await asyncio.sleep(0)
```

This is very likely the same hang Windows users report as *"stuck on run schema migrations"*. On
native x86 it is a timing race and usually wins; under emulation the timing shifts and it loses
every time. Being slower made a latent bug deterministic — which is a decent argument for testing
on slow platforms.

**AVX2 works under Rosetta, and the folklore is out of date.** The server requires AVX2 and the
widely repeated claim is that Rosetta cannot do it. It can. But verify it properly:
`grep avx2 /proc/cpuinfo` is a hardcoded string under Rosetta and proves nothing, and a test that
merely doesn't crash proves nothing either, because the compiler may have folded the instructions
away. [`scripts/avx-test/avx2-verify.c`](scripts/avx-test/avx2-verify.c) checks actual computed
results — `vpermd`, `vpgatherdd`, `vpermq`, `vpsllvd`, `vfmadd` — with a value passed in at
runtime. All pass.

## Requirements

The chip generation is not the interesting variable; RAM and macOS version are.

| | |
|---|---|
| Mac | Any Apple Silicon. The fault and the fix are architectural, not chip-specific — ARM atomics have required alignment since ARMv8.1. |
| macOS | AVX2 support in Rosetta arrived in macOS 15.x. Verify on your own machine with the test above before assuming anything. |
| RAM | **The real constraint.** Hagga Basin alone sits at ~11 GiB idle; give the VM 32 GB. 8 GB and 16 GB Macs are out — not for lack of CPU, but for lack of memory. |
| Disk | ~60 GB for the VM. |

Ports: UDP 7777–7810, TCP 31982. There is no direct IP connect — the server registers with Funcom
and shows up in the server browser, and if a port is wrong it simply never appears, with no error
anywhere.

## Scripts

| | |
|---|---|
| [`scripts/dune-patch.sh`](scripts/dune-patch.sh) | Applies (or reverts) the one-byte fix in the unpacked containerd layers. Idempotent, verifies 25 bytes of surrounding code before touching anything, refuses unknown builds. Re-run after any cluster rebuild — the patch lives in the unpacked layer, not in the image. |
| [`scripts/dune-status.sh`](scripts/dune-status.sh) | Battlegroup, `farm_state` (the `ready`/`alive` flags that decide whether a map is selectable), pods, server sets. Auto-detects the namespace. |
| [`scripts/rearch.py`](scripts/rearch.py) | Rewrites an OCI tarball's `architecture` from amd64 to arm64. Needed because containerd's CRI layer hides foreign-architecture images — `ctr images import` succeeds but kubelet never sees them. Metadata only; Rosetta runs the amd64 code regardless. |
| [`scripts/avx-test/`](scripts/avx-test/) | The AVX2 verification described above. |

Two more fixes worth knowing if you assemble the stack yourself: .NET services crash under Rosetta
in the translator itself (`BasicBlock requested for unrecognized address`) until you set
`DOTNET_EnableWriteXorExecute=0` — .NET's W^X double-mapping confuses binary translators, and this
applies to any .NET app under Rosetta. RabbitMQ dies in Erlang's BEAM JIT (`{badmap,provided_by}`);
run a native arm64 build instead, but copy Funcom's baked-in certificates into it, because their
game queue is TLS-only.

## What this repository does not do

- No patched binaries, no binary diffs, no prebuilt or modified container images.
- No mirrors of Funcom's images, depots, VHDX, or game assets.
- No tokens, credentials, or account data.
- No reconstruction of Funcom's backend APIs, and no attempt to make a server work without
  legitimate authorisation.

The fix is published as a fact — an offset and a byte — which each user applies to their own copy.

## Related work

All of these are x86-64; none of them cover ARM. They are better starting points than this
repository if your goal is actually running a server.

- [Official Funcom documentation](https://duneawakening.com/self-hosted-servers/) — Windows Pro + Hyper-V, the supported path.
- [benninger.ca — Dune server on Proxmox/KVM](https://benninger.ca/posts/dune-awakening-server-proxmox/) — boots Funcom's Alpine VHDX under KVM. The closest relative to this work.
- [n0logic/dune-linux-tools](https://github.com/n0logic/dune-linux-tools) — bare-metal Debian + k3s.
- [snapetech/DuneAwakeningSelfHost](https://github.com/snapetech/DuneAwakeningSelfHost) — Docker Compose ops toolkit.
- [adainrivers/dune-dedicated-server-manager](https://github.com/adainrivers/dune-dedicated-server-manager) — admin GUI for an already-running server.
- [CubeCoders AMP guide](https://discourse.cubecoders.com/t/dune-awakening-server-guide/40200) — managed deployment without Hyper-V.

On the Rosetta side: [lewurm's unaligned-atomics experiment][lewurm] (the macOS contrast case),
the [Linux kernel RFC for unaligned atomic emulation][rfc], [FEX-Emu #672](https://github.com/FEX-Emu/FEX/issues/672)
(how an emulator handles this properly, by decoding and emulating the instruction in a signal
handler), and [Apple's Rosetta performance guide](https://developer.apple.com/documentation/virtualization/accelerating-the-performance-of-rosetta)
(the TSO kernel patches).
