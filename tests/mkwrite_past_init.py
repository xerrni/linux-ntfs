#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
A store through a shared mapping into a page past the initialized size must
not make old disk contents readable between the old initialized size and
that page (fs/ntfs).

The write fault moves the initialized size up to the end of the faulting
page.  If nothing zeroes the range from the old initialized size up to the
page, the allocated tail of the cluster that held the old initialized size
reads back what the disk held before: data of deleted files.  It needs
clusters larger than a page.

Usage, in the test VM as root (see mkwrite_past_init.sh):
  mkwrite_past_init.py MNT CLUSTER_SIZE run    fill the free space with a
      marker and delete it, then run the cases and check the files in the
      page cache
  mkwrite_past_init.py MNT CLUSTER_SIZE check  after a remount: check the
      files on disk

Each case writes 4 KiB to a new file and fsyncs it, maps 4 MiB of it shared
while it is still 4 KiB long, grows it to 4 MiB with ftruncate(), stores 8
bytes through the mapping at the case's offset, then msync()s and unmaps.
The order matters: growing the file before mmap() lets mmap zero the range.
Offsets: 2 MiB, and the middle of the first cluster when that is at least
two pages in.  The file must hold the 4 KiB, the 8 bytes, and zeroes
everywhere else.  Prints one PASS or FAIL line per case.  Exit status 1 on
any FAIL.
"""
import ctypes
import mmap
import os
import sys

MARK = 0xA5
HEAD = b"\x5a" * 4096
STORE = b"\xc3" * 8
SIZE = 4 << 20

libc = ctypes.CDLL(None, use_errno=True)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]
libc.msync.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
MS_SYNC = 4
MAP_FAILED = ctypes.c_void_p(-1).value


def cases(cs):
    out = [("2M", 2 << 20)]
    if cs // 2 >= len(HEAD) + mmap.PAGESIZE:
        out.append(("mid-cluster", cs // 2))
    return out


def fill_marker(mnt):
    """Write the marker into every free cluster, then free them again."""
    path = os.path.join(mnt, "marker")
    buf = bytes([MARK]) * (1 << 20)
    with open(path, "wb") as f:
        try:
            while True:
                f.write(buf)
        except OSError:
            pass
    os.sync()
    os.unlink(path)
    os.sync()


def oserr(what):
    e = ctypes.get_errno()
    raise OSError(e, f"{what}: {os.strerror(e)}")


def run_case(path, off):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    try:
        os.write(fd, HEAD)
        os.fsync(fd)
        addr = libc.mmap(None, SIZE, mmap.PROT_READ | mmap.PROT_WRITE,
                         mmap.MAP_SHARED, fd, 0)
        if addr in (None, MAP_FAILED):
            oserr("mmap")
        os.ftruncate(fd, SIZE)
        ctypes.memmove(addr + off, STORE, len(STORE))
        if libc.msync(addr, SIZE, MS_SYNC):
            oserr("msync")
        if libc.munmap(addr, SIZE):
            oserr("munmap")
        os.fsync(fd)
    finally:
        os.close(fd)


def check(path, off, tag):
    with open(path, "rb") as f:
        data = f.read()
    want = bytearray(SIZE)
    want[:len(HEAD)] = HEAD
    want[off:off + len(STORE)] = STORE
    if len(data) != SIZE:
        print(f"FAIL: {tag}: size {len(data)}, want {SIZE}")
        return False
    if data == want:
        print(f"PASS: {tag}")
        return True
    # compare page by page; the expected contents hold no marker bytes
    wrong, first = 0, None
    for p in range(0, SIZE, 4096):
        a, w = data[p:p + 4096], want[p:p + 4096]
        if a != w:
            idx = [i for i in range(len(a)) if a[i] != w[i]]
            wrong += len(idx)
            if first is None:
                first = p + idx[0]
    stale = data.count(bytes([MARK]))
    print(f"FAIL: {tag}: {wrong} wrong bytes, {stale} of them old data "
          f"(marker), first at {first}: {data[first:first + 8].hex()}")
    return False


def main():
    if len(sys.argv) != 4 or sys.argv[3] not in ("run", "check"):
        print(__doc__.strip())
        return 2
    mnt, cs, phase = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    if phase == "run":
        fill_marker(mnt)
    ok = True
    for name, off in cases(cs):
        path = os.path.join(mnt, f"f-{name}")
        if phase == "run":
            run_case(path, off)
        where = "page cache" if phase == "run" else "on disk"
        ok &= check(path, off, f"mkwrite past init c{cs} store at {name} ({where})")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
