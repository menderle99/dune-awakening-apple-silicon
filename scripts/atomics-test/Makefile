# Minimal reproducer for the Rosetta-for-Linux unaligned-atomics fault.
# Build all three, run all three, compare. Takes about a minute.
#
#   make            build native arm64 + x86-64 macOS + static x86-64 Linux
#   make run-mac    run the two macOS binaries (native and Rosetta 2)
#   make run-linux  run the Linux binary in an amd64 container (Rosetta for Linux)
#
# The Linux build needs zig as a cross toolchain:  brew install zig

CC      ?= clang
ZIGCC   ?= zig cc
TARGET  ?= x86_64-linux-musl

all: unaligned-arm64 unaligned-rosetta2 unaligned-linux timing-rosetta2

unaligned-arm64: unaligned-atomics.c
	$(CC) -O1 -o $@ $<

unaligned-rosetta2: unaligned-atomics.c
	$(CC) -O1 -arch x86_64 -o $@ $<

unaligned-linux: unaligned-atomics.c
	$(ZIGCC) -target $(TARGET) -static -O1 -o $@ $<

timing-rosetta2: unaligned-atomics-timing.c
	$(CC) -O1 -arch x86_64 -o $@ $<

run-mac: unaligned-arm64 unaligned-rosetta2 timing-rosetta2
	@echo "--- native arm64 (LDADDAL) ---"      && ./unaligned-arm64
	@echo "--- x86-64 via Rosetta 2 (LOCK XADD) ---" && ./unaligned-rosetta2
	@echo "--- same, timed ---"                 && ./timing-rosetta2

# The binary has to live somewhere the VM actually mounts — the home directory
# is shared by default, /tmp usually is not.
run-linux: unaligned-linux
	@cp unaligned-linux $$HOME/.unaligned-linux-test
	@docker run --rm --platform linux/amd64 \
		-v "$$HOME/.unaligned-linux-test:/test:ro" alpine /test; \
		rc=$$?; rm -f $$HOME/.unaligned-linux-test; exit $$rc

clean:
	rm -f unaligned-arm64 unaligned-rosetta2 unaligned-linux timing-rosetta2

.PHONY: all run-mac run-linux clean
