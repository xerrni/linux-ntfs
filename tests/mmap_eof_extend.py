#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
Bytes stored through a shared mapping past the end of file, in the page that
holds the end of file, must read back as zeroes once the file grows over
them.

A store through a shared mapping may go anywhere in the page that holds the
end of file.  The bytes past the end stay in the page cache.  When the file
grows, the kernel must zero them from the old size up, or read(2) returns
them and writeback puts them on disk.  Since v6.13 (commit 52aecaee1c26
"mm: zero range of eof folio exposed by inode size extension")
pagecache_isize_extended() does that; generic writes call it from
iomap_write_iter() and truncate up calls it from ->setattr().  A file
system that raises i_size before iomap_write_iter() runs must zero the
range itself.

Usage, in the test VM as root (see mmap_eof_extend.sh):
  mmap_eof_extend.py DIR TAG run    run the cases in DIR and check them in
      the page cache
  mmap_eof_extend.py DIR TAG check  after a remount: check the files on disk

Each case writes OLD bytes (100, 1000 or 2048) of 0x5a to a new file and
fsyncs it, maps its first page shared, stores 'X' over [OLD, 4096) through
the mapping, unmaps it or keeps it mapped, then grows the file one of five
ways: a 16-byte pwrite at 64 KiB (past-page), a 16-byte pwrite at 3072 in
the same page (in-page), a 16-byte pwrite at 200 (in-record, only for the
100-byte file, whose data stays resident in its mft record), ftruncate to
64 KiB + 16 (truncate), or fallocate() to that size (falloc).  It reads
the file with read(2), then fsyncs it.  The file must hold the OLD bytes,
the 16 written bytes and zeroes everywhere else.  One PASS or FAIL line per
case; a FAIL names the bytes read in [OLD, 4096).  Exit status 1 on any
FAIL.

Example:
  python3 mmap_eof_extend.py /mnt c4096 run
"""
import ctypes
import mmap
import os
import sys

PAGE = 4096
OLD_FILL = 0x5A
STALE = ord("X")
NEW = b"\xc3" * 16
OLD_SIZES = (100, 1000, 2048)
GROW = {	# name: (how, offset or new size)
    "past-page": ("pwrite", 64 << 10),
    "in-page": ("pwrite", 3072),
    "in-record": ("pwrite", 200),
    "truncate": ("truncate", (64 << 10) + 16),
    "falloc": ("falloc", (64 << 10) + 16),
}

libc = ctypes.CDLL(None, use_errno=True)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]
libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
MAP_FAILED = ctypes.c_void_p(-1).value


def cases():
    for old in OLD_SIZES:
        for unmap in (True, False):
            for grow in GROW:
                how, arg = GROW[grow]
                if how == "pwrite" and arg < old:
                    continue
                name = f"old{old}-{'unmapped' if unmap else 'mapped'}-{grow}"
                yield name, old, unmap, grow


def expected(old, grow):
    how, arg = GROW[grow]
    size = arg if how in ("truncate", "falloc") else arg + len(NEW)
    want = bytearray(size)
    want[:old] = bytes([OLD_FILL]) * old
    if how == "pwrite":
        want[arg:arg + len(NEW)] = NEW
    return bytes(want)


def oserr(what):
    e = ctypes.get_errno()
    raise OSError(e, f"{what}: {os.strerror(e)}")


def run_case(path, old, unmap, grow):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    addr = None
    try:
        os.write(fd, bytes([OLD_FILL]) * old)
        os.fsync(fd)
        addr = libc.mmap(None, PAGE, mmap.PROT_READ | mmap.PROT_WRITE,
                         mmap.MAP_SHARED, fd, 0)
        if addr in (None, MAP_FAILED):
            addr = None
            oserr("mmap")
        ctypes.memset(addr + old, STALE, PAGE - old)
        if unmap:
            if libc.munmap(addr, PAGE):
                oserr("munmap")
            addr = None
        how, arg = GROW[grow]
        if how == "pwrite":
            if os.pwrite(fd, NEW, arg) != len(NEW):
                raise OSError("short pwrite")
        elif how == "falloc":
            os.posix_fallocate(fd, 0, arg)
        else:
            os.ftruncate(fd, arg)
        data = os.pread(fd, 1 << 20, 0)
        os.fsync(fd)
        return data
    finally:
        if addr is not None:
            libc.munmap(addr, PAGE)
        os.close(fd)


def ranges(data, lo, hi):
    """Runs of equal bytes in data[lo:hi], as 'start-end:value' strings."""
    out, i = [], lo
    while i < hi:
        j = i
        while j < hi and data[j] == data[i]:
            j += 1
        v = data[i]
        out.append(f"{i}-{j}:{chr(v) if 0x20 < v < 0x7f else f'0x{v:02x}'}")
        i = j
    return out


def check(data, old, grow, tag):
    want = expected(old, grow)
    if data == want:
        print(f"PASS: {tag}")
        return True
    end = min(PAGE, len(data))
    stale = data[old:end].count(STALE)
    if len(data) != len(want):
        why = f"size {len(data)}, want {len(want)}"
    else:
        bad = [i for i in range(len(want)) if data[i] != want[i]]
        why = f"{len(bad)} wrong bytes, first at {bad[0]}"
    print(f"FAIL: {tag}: {why}; {stale} 'X' bytes in [{old}, {end}); "
          f"bytes there: {' '.join(ranges(data, old, end)[:8])}")
    return False


def main():
    if len(sys.argv) != 4 or sys.argv[3] not in ("run", "check"):
        print(__doc__.strip())
        return 2
    d, tag, phase = sys.argv[1:]
    ok = True
    for name, old, unmap, grow in cases():
        path = os.path.join(d, f"f-{name}")
        if phase == "run":
            data = run_case(path, old, unmap, grow)
            where = "read(2) right away"
        else:
            with open(path, "rb") as f:
                data = f.read()
            where = "after fsync and remount"
        ok &= check(data, old, grow, f"mmap eof extend {tag} {name} ({where})")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
