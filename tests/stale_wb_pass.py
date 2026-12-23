#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Targeted reproducer for writeback through a stale mapping (fs/ntfs, without
"ntfs: do not write back through a stale mapping").

ntfs_writeback_range() maps a range once and writes every later dirty folio of
the same pass through that mapping. Here one pass over a large dirty file in
one extent is under way when a range near its end is punched and written again.
The pass then writes the new data to the clusters that the punch has freed and
marks the folio clean, so the data is lost: the range reads as zeroes or as
something else once the page cache is dropped.

  stale_wb_pass.py FILE SECONDS [MIB]

Exit status 1 on the first loss, 0 otherwise, with the number of rounds. MIB
(default 64) is the size of the file.
Example: python3 stale_wb_pass.py /mnt/t/f 60
"""
import ctypes
import os
import random
import sys
import threading
import time

if len(sys.argv) < 3 or sys.argv[1] in ("-h", "--help"):
    print(__doc__.strip())
    sys.exit(0 if len(sys.argv) > 1 else 2)
path, seconds = sys.argv[1], float(sys.argv[2])
size = (int(sys.argv[3]) if len(sys.argv) > 3 else 64) << 20
libc = ctypes.CDLL(None, use_errno=True)
libc.sync_file_range.argtypes = [ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong, ctypes.c_uint]
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong]
SYNC_FILE_RANGE_WRITE = 2
PUNCH = 0x02 | 0x01     # FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE
HOLE = 1 << 20

rnd = random.Random(int(os.environ.get("SEED", "1")))
fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
rounds, took = 0, 0.02
end = time.monotonic() + seconds
while time.monotonic() < end:
    # one extent: allocated in one go
    os.ftruncate(fd, 0)
    os.pwrite(fd, bytes([1]) * size, 0)
    os.fsync(fd)
    os.pwrite(fd, bytes([2]) * size, 0)

    def one_pass():
        global took
        t = time.monotonic()
        libc.sync_file_range(fd, 0, 0, SYNC_FILE_RANGE_WRITE)
        took = time.monotonic() - t

    thread = threading.Thread(target=one_pass)
    thread.start()
    time.sleep(rnd.random() * took * 0.8)
    off = size - rnd.randrange(1, 9) * HOLE
    if libc.fallocate(fd, PUNCH, off, HOLE):
        sys.exit(f"punch: {os.strerror(ctypes.get_errno())}")
    os.pwrite(fd, bytes([3]) * HOLE, off)
    thread.join()
    os.fsync(fd)
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    want = bytes([2]) * off + bytes([3]) * HOLE + bytes([2]) * (size - off - HOLE)
    got = os.pread(fd, size, 0)
    rounds += 1
    if got != want:
        i = next(k for k in range(size) if got[k] != want[k])
        print(f"STALE: round {rounds}, offset {i:#x} (punched and written: {off:#x} + {HOLE:#x}): "
              f"got {got[i]}, want {want[i]}; one pass takes {took * 1000:.0f} ms")
        sys.exit(1)
print(f"{rounds} rounds, one pass takes {took * 1000:.0f} ms")
