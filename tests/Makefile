# SPDX-License-Identifier: GPL-2.0-or-later
# C helpers of the guest scripts: make -C tests
CFLAGS ?= -O2 -Wall
HELPERS = killed_short_write killed_write_mmap stale_write_mapping aio_dio_partial readahead_past_runlist short_copy_wb_drop init_extend_stale eof_folio_race vdl_write_stale compressed_short_copy zero_gap_race vdl_short_copy

all: $(HELPERS)

clean:
	rm -f $(HELPERS)

.PHONY: all clean

readahead_past_runlist: LDLIBS += -pthread

eof_folio_race: LDLIBS += -pthread

compressed_short_copy: LDLIBS += -pthread

vdl_short_copy: LDLIBS += -pthread
