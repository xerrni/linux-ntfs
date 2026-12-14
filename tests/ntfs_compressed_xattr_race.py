#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Rewrite a fragmented compressed file while other processes read its EAs.

    ntfs_compressed_xattr_race.py FILE SIZE_KB SECONDS [READERS]

FILE is an empty file marked compressed on a volume whose free space is
split into small holes, so its mapping pairs need many extent records and an
attribute list. The writer fills it with incompressible data and then
rewrites random 64 KiB pieces. Every rewrite changes the runs, and with them
the mapping pairs and often the attribute list. READERS (default 3)
processes look up a missing EA in a loop, which walks the attribute list
under mrec_lock. A writer that does not take mrec_lock frees the list under
them (KASAN: use-after-free). At the end the file must read back.
"""
import os
import random
import sys
import time

path, kb, seconds = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
readers = int(sys.argv[4]) if len(sys.argv) > 4 else 3
PIECE = 64 << 10
pieces = (kb << 10) // PIECE
rnd = random.Random(7)
end = time.monotonic() + seconds

pids = []
for _ in range(readers):
    pid = os.fork()
    if pid == 0:
        n = 0
        while time.monotonic() < end:
            for _ in range(200):
                try:
                    os.getxattr(path, "user.missing")
                except OSError:
                    pass
                n += 1
        print("reader: %d lookups" % n, flush=True)
        os._exit(0)
    pids.append(pid)

data = [rnd.randbytes(PIECE) for _ in range(pieces)]
fd = os.open(path, os.O_RDWR)
writes = 0
for i in range(pieces):
    assert os.pwrite(fd, data[i], i * PIECE) == PIECE
while time.monotonic() < end:
    i = rnd.randrange(pieces)
    data[i] = rnd.randbytes(PIECE)
    assert os.pwrite(fd, data[i], i * PIECE) == PIECE
    writes += 1
os.fsync(fd)
for pid in pids:
    os.waitpid(pid, 0)
with open("/proc/sys/vm/drop_caches", "w") as f:
    f.write("3")
bad = [i for i in range(pieces) if os.pread(fd, PIECE, i * PIECE) != data[i]]
print("writer: %d rewrites of %d pieces, %d pieces differ" % (writes, pieces, len(bad)))
sys.exit(1 if bad else 0)
