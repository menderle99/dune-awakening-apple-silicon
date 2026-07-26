# Builds a static x86-64 binary you can run inside an x86-64 container on the
# Apple Silicon VM. zig is the least painful cross toolchain on macOS:
#   brew install zig
#
# -O1 keeps the intrinsics from being folded away entirely while still compiling
# in reasonable time; the runtime argument in main() is the real safeguard.

CC ?= zig cc
TARGET ?= x86_64-linux-musl

avx2-verify: avx2-verify.c
	$(CC) -target $(TARGET) -static -mavx2 -mfma -O1 -o $@ $<

clean:
	rm -f avx2-verify

.PHONY: clean
