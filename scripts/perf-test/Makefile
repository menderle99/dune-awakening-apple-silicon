# Same source, three ways: native arm64, x86-64 under Rosetta, x86-64 under QEMU.
# The point is to separate "translation" from "emulation" with numbers rather
# than adjectives.
#
#   make run     build all three and run them
#
# Needs zig as a cross compiler (brew install zig) and a running colima VM.

ZIGCC ?= zig cc

all: bench_arm64 bench_x86

bench_arm64: translation-overhead.c
	$(ZIGCC) -target aarch64-linux-musl -static -O2 -o $@ $<

bench_x86: translation-overhead.c
	$(ZIGCC) -target x86_64-linux-musl -static -O2 -o $@ $<

# The binaries have to sit somewhere the VM mounts; $HOME is shared by default.
run: all
	@cp bench_arm64 bench_x86 $$HOME/
	@echo "=== native arm64 ==="
	@docker run --rm --platform linux/arm64 -v "$$HOME/bench_arm64:/b:ro" alpine /b
	@echo "=== x86-64 under Rosetta ==="
	@docker run --rm --platform linux/amd64 -v "$$HOME/bench_x86:/b:ro" alpine /b
	@echo "=== x86-64 under QEMU emulation ==="
	@docker run --rm --platform linux/arm64 -v "$$HOME/bench_x86:/b:ro" alpine \
		sh -c 'apk add -q --no-cache qemu-x86_64 && qemu-x86_64 /b'
	@rm -f $$HOME/bench_arm64 $$HOME/bench_x86

clean:
	rm -f bench_arm64 bench_x86

.PHONY: all run clean
