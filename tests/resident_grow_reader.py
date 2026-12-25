#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Writes that move a small file out of its MFT record, against readers or writeback.

    resident_grow_reader.py FILE SECONDS buffered|direct read|flush

Run by resident_grow_reader.sh, which says what it is about.
Example: resident_grow_reader.py /mnt/m/f 5 buffered flush
"""
import collections
import ctypes
import errno
import mmap
import os
import sys
import time

libc = ctypes.CDLL(None)
path, secs, how, other = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4]
flags = os.O_RDWR | (os.O_DIRECT if how == "direct" else 0)
fd = os.open(path, os.O_CREAT | flags, 0o644)
buf = mmap.mmap(-1, 4096)
buf.write(b"\x11" * 4096)
stop = mmap.mmap(-1, 4096)
pids = []
for _ in range(3):
    pid = os.fork()
    if not pid:
        rfd = os.open(path, os.O_RDONLY)
        while not stop[0]:
            if other == "flush":        # as the flusher does, without the inode lock
                libc.syscall(277, rfd, ctypes.c_long(0), ctypes.c_long(0), 2)
                continue
            os.posix_fadvise(rfd, 0, 4096, os.POSIX_FADV_DONTNEED)
            os.pread(rfd, 4096, 0)
        os._exit(0)
    pids.append(pid)

end = time.monotonic() + secs
tries = 0
errors = collections.Counter()
while time.monotonic() < end:
    os.ftruncate(fd, 0)             # resident again
    os.pwrite(fd, memoryview(buf)[:512], 0)
    tries += 1
    try:
        n = os.pwrite(fd, memoryview(buf)[:1536], 512)
        if n != 1536:
            errors[f"short write of {n}"] += 1
    except OSError as e:
        errors[errno.errorcode[e.errno]] += 1
stop[0] = 1
for pid in pids:
    os.waitpid(pid, 0)
print(f"{how}, {other}: {tries} writes, failed: {dict(errors) or 'none'}")
sys.exit(1 if errors or not tries else 0)
