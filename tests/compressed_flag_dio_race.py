#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Set the compression flag of an empty file while a direct write waits.

    compressed_flag_dio_race.py DIR SECONDS

Each round makes an empty file. One process sets the compression flag, the
other writes 4 KiB with O_DIRECT. A write that returns success must leave a
file of 4 KiB with that data. "hits" counts the rounds in which the write
passed the check for compressed files and the flag was set all the same.
Example: compressed_flag_dio_race.py /mnt/ntfs 10
"""
import mmap
import os
import random
import struct
import sys
import time

ATTRIB = "system.ntfs_attrib_be"
folder, seconds = sys.argv[1], float(sys.argv[2])
shared = mmap.mmap(-1, 4096)            # u32 round to run, u32 round done
buf = mmap.mmap(-1, 4096)
buf[:] = b"W" * 4096


def get(i):
    return struct.unpack_from("I", shared, i * 64)[0]


def put(i, v):
    struct.pack_into("I", shared, i * 64, v)


def spin(n):
    for _ in range(n):
        pass


STOP = 0xffffffff
pid = os.fork()
if pid == 0:
    rnd, n = random.Random(1), 0
    while True:
        n += 1
        while get(0) not in (n, STOP):
            pass
        if get(0) == STOP:
            os._exit(0)
        spin(rnd.randrange(60))
        try:
            os.setxattr(f"{folder}/r{n}", ATTRIB, b"\0\0\x08\0")
        except OSError:
            pass
        put(1, n)

rnd = random.Random(2)
end = time.monotonic() + seconds
n = hits = bad = 0
while time.monotonic() < end:
    n += 1
    path = f"{folder}/r{n}"
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_DIRECT)
    if n % 2:                           # already has no room in its MFT record
        os.pwrite(fd, buf, 0)
        os.ftruncate(fd, 0)
    put(0, n)
    spin(rnd.randrange(60))
    try:
        r = os.pwrite(fd, buf, 0)
    except OSError as e:
        r = -e.errno
    while get(1) != n:
        pass
    size = os.fstat(fd).st_size
    os.close(fd)
    flag = os.getxattr(path, ATTRIB)[2] & 8
    hits += r > 0 and bool(flag)
    if r > 0:
        with open(path, "rb") as f:
            data = f.read()
        if size != r or data != b"W" * r:
            bad += 1
            if bad < 6:
                print(f"BAD round {n}: the write returned {r}, size {size}, {len(data)} bytes read")
    os.unlink(path)
put(0, STOP)
os.waitpid(pid, 0)
print(f"END {n} rounds, {hits} hits, {bad} bad")
sys.exit(1 if bad else 0)
