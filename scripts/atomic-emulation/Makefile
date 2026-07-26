# The SIGBUS handler that lets the server keep its atomics, and the reproducer
# that proves it works.
#
#   make                build the library and the reproducer
#   make prove          run the whole proof (needs a running colima VM)
#
# Both must be x86-64 and glibc-linked, matching the server image (Ubuntu 24.04,
# glibc 2.39). zig is used as the cross compiler: brew install zig

ZIGCC   ?= zig cc
TARGET  ?= x86_64-linux-gnu.2.39
IMAGE   ?= registry.funcom.com/funcom/self-hosting/seabass-server:2051294-0-shipping
STAGE   ?= $(HOME)/.dune-atomic-emulation

all: unaligned_atomic.so repro

unaligned_atomic.so: unaligned_atomic.c
	$(ZIGCC) -target $(TARGET) -shared -fPIC -O2 -o $@ $<

repro: repro.c
	$(ZIGCC) -target $(TARGET) -O2 -pthread -o $@ $<

# The proof, in one command. Eight threads increment the same granule-crossing
# counter 100000 times each. With the old byte patch the total comes up short —
# those are exactly the replication updates that never get sent. With the
# handler it is exact.
prove: all
	@mkdir -p $(STAGE) && cp unaligned_atomic.so repro $(STAGE)/
	@echo "== without the handler (equivalent to the f0->90 byte patch) =="
	@docker run --rm --platform linux/amd64 -v "$(STAGE):/e:ro" $(IMAGE) \
		/e/repro mt-nop 8 100000 | tail -1
	@echo "== with the handler =="
	@docker run --rm --platform linux/amd64 -v "$(STAGE):/e:ro" \
		-e LD_PRELOAD=/e/unaligned_atomic.so $(IMAGE) \
		/e/repro mt-lock 8 100000 | tail -1
	@rm -rf $(STAGE)

clean:
	rm -f unaligned_atomic.so repro

.PHONY: all prove clean
