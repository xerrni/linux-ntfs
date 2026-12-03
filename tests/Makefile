# SPDX-License-Identifier: GPL-2.0-or-later
# C helpers of the guest scripts: make -C tests
CFLAGS ?= -O2 -Wall
HELPERS = killed_short_write killed_write_mmap stale_write_mapping aio_dio_partial syz_iomap_iter readahead_past_runlist

all: $(HELPERS)

clean:
	rm -f $(HELPERS)

.PHONY: all clean

syz_iomap_iter: LDLIBS += -pthread

readahead_past_runlist: LDLIBS += -pthread
