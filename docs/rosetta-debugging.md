# Debugging an x86 process under Rosetta for Linux

Most of this is not specific to Dune. If you run x86-64 Linux binaries under Rosetta on Apple
Silicon — in colima, Lima, Docker Desktop, anywhere — and you need to look inside one, this is what
works and what does not.

## Rosetta ships a GDB remote stub, and nobody documents it

Set `ROSETTA_DEBUGSERVER_PORT` and Rosetta opens a GDB Remote Serial Protocol server. The variable
appears in Rosetta's own usage text inside the binary (file offset `0x7542`):

```
ROSETTA_DEBUGSERVER_PORT    wait for a debugger connection on given port
```

Apple documents it nowhere. It presents the **x86-64** target — registers, memory, breakpoints — of
a process the kernel only knows as ARM64. Verified working:

- full x86-64 register set (`rax`…`r15`, `rip`, flags, `xmm0-15`, `mxcsr`; 536-byte `g` packet)
- memory read **and write** at guest addresses
- software breakpoints — Rosetta invalidates its JIT cache correctly, so an `0xCC` written through
  the stub actually traps and `rip` lands at breakpoint+1
- **hardware write watchpoints** (`Z2`), which fire and report `T05watch:<addr>`
- single-step via `vCont;s`, async interrupt with a raw `0x03`
- thread enumeration (`qfThreadInfo`) with per-thread registers (`Hg<tid>` then `g`)

### Five ways to shoot yourself

1. **It needs `CAP_SYS_PTRACE`.** Without it Rosetta aborts at startup with
   `rosetta error: ptrace seize failed with error 1`. In Docker: `--cap-add=SYS_PTRACE`.
2. **It blocks before the first guest instruction.** This is a start-time facility, not an attach.
   Your debugger must connect before anything runs.
3. **The variable poisons every x86 process that sees it** — including the container's entrypoint
   shell and every later `docker exec`, all of which will hang waiting for a debugger. Set it for
   the one binary you care about, not container-wide. In our case that meant patching the last
   `exec` line of the launcher script.
4. **`D` (detach) kills the guest** — it exits 133. The only safe way out is to send `vCont;c` and
   then close the socket.
5. **A bare `s` packet kills the process** (`no handlers found for <s>`). Use `vCont;s`.

Several query packets return empty (`qHostInfo`, `qProcessInfo`, `qMemoryRegionInfo`,
`jThreadsInfo`), so in gdb you have to `set architecture i386:x86-64` by hand.

## What does not work

- **Native aarch64 gdb** attaches fine but sees only ARM64: `Invalid register 'rax'`, and `$pc`
  sits inside Rosetta's RWX JIT region. It *can* still read guest memory at guest addresses.
- **An x86 gdb running under Rosetta** cannot ptrace at all — `Couldn't get registers:
  Input/output error`, the same failure reported in `docker/for-mac#6921`.

## /proc/pid/mem works, and the guest base is deterministic

Reading `/proc/<pid>/mem` at guest addresses returns the correct x86 image, non-invasively, without
ptrace and without stopping anything. Two traps:

- `/proc/<pid>/exe` and `/proc/<pid>/auxv` describe the **translator**, not the guest. Get the base
  from `/proc/<pid>/maps`.
- The PIE base is **deterministically `0x555555554000`** even with `randomize_va_space=2`. Rosetta
  confirms it itself via `qOffsets: Text=555555554000`. Across repeated runs the guest base never
  moved while the ARM64 stack did.

For address arithmetic on the ELF: our server binary has **three** LOAD segments with file-offset
deltas `+0x0`, `+0x1000` and `+0x2000`. The common shortcut "VMA equals file offset" only holds for
the first one.

## Testing whether Rosetta computes correctly

If you suspect the translation layer of miscomputing, do not reason about it — measure it. Build one
static binary and run the *same bytes* under Rosetta and on real x86:

```sh
zig cc -target x86_64-linux-musl -static -O2 -mavx2 -mfma -msse4.2 -o t t.c
```

Print results as raw bit patterns, feed inputs through `volatile` so nothing is constant-folded, and
diff the two outputs. Worth covering, because these are where architectures genuinely disagree:

- `minps`/`maxps` with NaN and with `+0`/`-0` (x86 returns the second operand; ARM does not)
- `cvttps2dq` / `cvttss2si` on overflow, NaN and ±inf (x86 yields the "integer indefinite"
  `0x80000000`; ARM saturates)
- `dpps` summation order, `ptest` flag semantics, `blendv` sign-bit selection
- all four rounding modes, variable shifts with counts ≥ 32, denormals and MXCSR FTZ/DAZ

In our case every one of those was **bit-identical**. Only `vrsqrtps`/`vrcpps` differed, by about
1 ULP, which the x86 specification explicitly allows for those approximations.

### A caveat about memory-ordering tests

Testing whether Rosetta honours x86-TSO is much harder than testing arithmetic, and it is easy to
fool yourself. Four attempts of ours failed in instructive ways:

- a per-iteration handshake serialises the threads under emulation, so nothing interleaves;
- counting "did thread B observe A's write" cannot distinguish real interleaving from B simply
  running after A finished;
- a 1M-cell pass completes in under 20 ms, which is shorter than the thread start skew under
  translation — one thread wins every single cell;
- even a `pthread_barrier` per pass is too slow to wake both threads together.

Always report a sensitivity metric alongside the result — how often each thread reached a cell
first. If that split is lopsided, a clean "no violations" result means nothing. On native x86 the
same harness produced 12M/13M splits and caught 9.4M legal store-buffer reorderings out of 25M, so
it works; under Rosetta we never got it sensitive enough to conclude anything.

## Running a Docker-based Dune stack under Rosetta

Four adaptations were needed, and none of them are optional. They apply to any docker-compose Dune
setup on Apple Silicon, not just ours:

1. **Strip the i386 packages** from any tooling image that installs SteamCMD (`dpkg
   --add-architecture i386`, `lib32gcc-s1`, `lib32stdc++6`). SteamCMD is a 32-bit x86 binary and
   cannot be built or run on an arm64 image; pre-load the depot images instead.
2. **Replace Funcom's RabbitMQ image with a native arm64 hybrid.** Their image dies under Rosetta in
   the Erlang BEAM JIT (`{badmap,provided_by}`). Build `FROM rabbitmq:3.13.7-management` and copy
   `cacert.pem`, `cert.pem`, `key.pem` out of Funcom's image, then tag it under Funcom's name.
3. **Set `DOTNET_EnableWriteXorExecute=0`** for the .NET workloads (director, text router, gateway).
   Without it Rosetta's translator fails on JIT-generated code with `assertion failed [block !=
   nullptr] ... BuilderBase.h:550`.
4. **Patch Funcom's `db-utils` `api.py`.** Its `__run_cmd` spins at EOF without yielding, allocating
   an asyncio timer per iteration until the VM runs out of memory — the database init dies with a
   bare `Killed`. One `await asyncio.sleep(0)` before `exit_code = transport.get_returncode()` fixes
   it. This is a Funcom bug and also explains sporadic "stuck on run schema migrations" reports on
   x86.

Bake the one-byte Rosetta fix into the **image** with `docker commit` rather than patching unpacked
layers, otherwise every container recreation loses it. Note that colima's Docker uses the containerd
snapshotter, so layers live under `/var/lib/docker/rootfs/overlayfs/<id>/…` and **not** under
`overlay2/*/diff`. A patch applied to a running container's rootfs survives `docker restart` but not
`docker rm` + `run`.
