#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
A store through a shared mapping into the page that held the end of file,
made after a write grew the file past it, must reach the disk.

A shared mapping of the page that holds the end of file becomes writable at
its first store, through ->page_mkwrite(). When the file then grows, the
kernel must write-protect that page again (pagecache_isize_extended(), and
for ntfs ntfs_pagecache_extend()), so that the next store past the old end
goes through ->page_mkwrite() and the file system can allocate or reserve
the clusters there. ntfs raised i_size for an extending write in
ntfs_expand_for_write() without doing this, so a later store past the old
end only dirtied the page, and writeback found no cluster for it.

Usage, in the test VM as root (see mmap_store_after_extend.sh):
  mmap_store_after_extend.py DIR TAG run    run the cases in DIR, check
      them with read(2)
  mmap_store_after_extend.py DIR TAG check  after a remount: check the
      files on disk

Each case writes OLD bytes (1, 1000 or 2048) of 0x5a to a new file, fsyncs
it and drops it from the page cache, maps its first page shared, stores 'A'
at offset 0, grows the file one of three ways: a 16-byte pwrite at 3072 in
the same page (in-page), a 16-byte pwrite at 64 KiB (past-page), or
ftruncate to 64 KiB + 16 (truncate, which already write-protects the page),
then stores 'S' at STORE (1536, or 2600 when OLD is 2048) through the same
mapping, msyncs and unmaps it. The file must hold 'A', the rest of the OLD
bytes, 'S' at STORE, the 16 written bytes and zeroes everywhere else. One
PASS or FAIL line per case; exit status 1 on any FAIL.

Example:
  python3 mmap_store_after_extend.py /mnt c1024 run
"""
import ctypes
import mmap
import os
import sys

PAGE = 4096
OLD_FILL = 0x5A
FIRST = ord("A")
STORED = ord("S")
NEW = b"\xc3" * 16
OLD_SIZES = (1, 1000, 2048)
GROW = {	# name: (how, offset or new size)
    "in-page": ("pwrite", 3072),
    "past-page": ("pwrite", 64 << 10),
    "truncate": ("truncate", (64 << 10) + 16),
}
POSIX_FADV_DONTNEED = 4
MS_SYNC = 4

libc = ctypes.CDLL(None, use_errno=True)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]
libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
libc.msync.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
MAP_FAILED = ctypes.c_void_p(-1).value


def cases():
    for old in OLD_SIZES:
        for grow in GROW:
            yield f"old{old}-{grow}", old, grow


def store_at(old):
    return 2600 if old >= 2048 else 1536


def expected(old, grow):
    how, arg = GROW[grow]
    size = arg if how == "truncate" else arg + len(NEW)
    want = bytearray(size)
    want[:old] = bytes([OLD_FILL]) * old
    want[0] = FIRST
    want[store_at(old)] = STORED
    if how == "pwrite":
        want[arg:arg + len(NEW)] = NEW
    return bytes(want)


def oserr(what):
    e = ctypes.get_errno()
    raise OSError(e, f"{what}: {os.strerror(e)}")


def run_case(path, old, grow):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    addr = None
    try:
        os.write(fd, bytes([OLD_FILL]) * old)
        os.fsync(fd)
        os.posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED)
        addr = libc.mmap(None, PAGE, mmap.PROT_READ | mmap.PROT_WRITE,
                         mmap.MAP_SHARED, fd, 0)
        if addr in (None, MAP_FAILED):
            addr = None
            oserr("mmap")
        ctypes.memset(addr, FIRST, 1)
        how, arg = GROW[grow]
        if how == "pwrite":
            if os.pwrite(fd, NEW, arg) != len(NEW):
                raise OSError("short pwrite")
        else:
            os.ftruncate(fd, arg)
        ctypes.memset(addr + store_at(old), STORED, 1)
        if libc.msync(addr, PAGE, MS_SYNC):
            oserr("msync")
        if libc.munmap(addr, PAGE):
            oserr("munmap")
        addr = None
        os.fsync(fd)
        return os.pread(fd, 1 << 20, 0)
    finally:
        if addr is not None:
            libc.munmap(addr, PAGE)
        os.close(fd)


def check(data, old, grow, tag):
    want = expected(old, grow)
    if data == want:
        print(f"PASS: {tag}")
        return True
    at = store_at(old)
    if len(data) != len(want):
        why = f"size {len(data)}, want {len(want)}"
    else:
        bad = [i for i in range(len(want)) if data[i] != want[i]]
        why = f"{len(bad)} wrong bytes, first at {bad[0]}"
    got = f"0x{data[at]:02x}" if at < len(data) else "past the end"
    print(f"FAIL: {tag}: {why}; byte {at} is {got}, want 'S'")
    return False


def main():
    if len(sys.argv) != 4 or sys.argv[3] not in ("run", "check"):
        print(__doc__.strip())
        return 2
    d, tag, phase = sys.argv[1:]
    ok = True
    for name, old, grow in cases():
        path = os.path.join(d, f"f-{name}")
        if phase == "run":
            data = run_case(path, old, grow)
            where = "read(2) right away"
        else:
            with open(path, "rb") as f:
                data = f.read()
            where = "after fsync and remount"
        ok &= check(data, old, grow,
                    f"mmap store after extend {tag} {name} ({where})")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
