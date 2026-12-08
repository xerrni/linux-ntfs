#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
A non-blocking direct write that fails with EAGAIN must not have written
any of its data.

A direct write over an allocated range followed by a hole is mapped in two
parts, and iomap submits the bios of the first part before it maps the
second. ntfs does not fill holes with direct I/O and returns -EAGAIN for
the hole of a RWF_NOWAIT write, so the write failed with EAGAIN after its
first part was on the disk. io_uring then retries the whole write from a
worker, which writes the first part a second time.

Usage, in the test VM as root (see dio_nowait_hole.sh):
  dio_nowait_hole.py DIR TAG [--info]

With --info a failure prints an INFO line and does not count: ext4 maps a
NOWAIT direct write extent by extent too and fails the same way (seen on
7.3-era kernels), so it is a reference, not a control.

The case writes 192 KiB of 'A' to a new file, fsyncs it, punches a hole in
64 KiB to 128 KiB with FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, drops
the file from the page cache, and writes 128 KiB of 'C' at offset 0 with
O_DIRECT and RWF_NOWAIT. A write of N bytes must leave 'C' in [0, N) and
the old contents after it: 'A' in the allocated parts, zeroes in the hole.
EAGAIN counts as a write of 0 bytes. Prints a PASS, FAIL or SKIP line;
exit status 1 on FAIL.

Example:
  python3 dio_nowait_hole.py /mnt c4096
"""
import ctypes
import errno
import mmap
import os
import sys

KIB = 1024
SIZE = 192 * KIB
HOLE = (64 * KIB, 128 * KIB)
WRITE = 128 * KIB
FALLOC_FL_KEEP_SIZE = 1
FALLOC_FL_PUNCH_HOLE = 2

libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long,
                           ctypes.c_long]


def punch(fd, start, end):
    if libc.fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
                      start, end - start):
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))


def expected(done):
    old = bytearray(b"A" * SIZE)
    old[HOLE[0]:HOLE[1]] = bytes(HOLE[1] - HOLE[0])
    old[0:done] = b"C" * done
    return bytes(old)


def read_back(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        return os.pread(fd, SIZE, 0)
    finally:
        os.close(fd)


def main():
    info = sys.argv[3:] == ["--info"]
    if len(sys.argv) != 3 and not info:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    path = os.path.join(sys.argv[1], "dio-nowait-hole")
    tag = sys.argv[2]
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        os.pwrite(fd, b"A" * SIZE, 0)
        os.fsync(fd)
        try:
            punch(fd, *HOLE)
        except OSError as e:
            print(f"SKIP {tag}: punch hole: {e}")
            return 0
        os.fsync(fd)
        if os.lseek(fd, 0, os.SEEK_HOLE) != HOLE[0]:
            print(f"SKIP {tag}: no hole at {HOLE[0]}")
            return 0
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    finally:
        os.close(fd)

    buf = mmap.mmap(-1, WRITE)
    buf.write(b"C" * WRITE)
    fd = os.open(path, os.O_WRONLY | os.O_DIRECT)
    try:
        done = os.pwritev(fd, [buf], 0, os.RWF_NOWAIT)
        how = f"wrote {done}"
    except OSError as e:
        if e.errno != errno.EAGAIN:
            raise
        done = 0
        how = "EAGAIN"
    finally:
        os.close(fd)
        buf.close()

    got = read_back(path)
    want = expected(done)
    if got == want:
        print(f"PASS {tag}: {how}")
        return 0
    bad = next(i for i in range(SIZE) if got[i] != want[i])
    print(f"{'INFO' if info else 'FAIL'} {tag}: {how}, byte {bad} is "
          f"{got[bad:bad + 1]!r}, expected {want[bad:bad + 1]!r}")
    return 0 if info else 1


if __name__ == "__main__":
    sys.exit(main())
