#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""O_DIRECT appends race with readers. Run by dio_append.sh.

    dio_append.py MNT CLUSTER_SIZE SECONDS

The caller filled the free space with 0x5a and freed it. One process appends
to a file with O_DIRECT: 512 bytes to 6 clusters at a time and up to 2 MiB now
and then, sometimes after a gap, sometimes from a buffer whose end cannot be
read (a short write). The others read what is being written and the last part of the file through new
mappings, pread() and splice(), and drop its page cache. No reader may see 0x5a, and the file must
hold what was written, with zeroes in the gaps, also from the disk.

Before that, an append waits for its source page (userfaultfd) after it has
mapped its clusters, and they are read meanwhile.

Example: dio_append.py /mnt/m 4096 5
"""
import ctypes
import fcntl
import mmap
import os
import random
import signal
import struct
import sys
import threading
import time

mnt, CS, secs = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
PAGE = 4096
libc = ctypes.CDLL(None, use_errno=True)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t] + [ctypes.c_int] * 3 + [ctypes.c_long]
libc.mprotect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
libc.pwrite.restype = ctypes.c_ssize_t
libc.pwrite.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long]
path = f"{mnt}/da"
stop = mmap.mmap(-1, 4096)
end = time.monotonic() + secs


def reader(kind, seed):
    rnd = random.Random(seed)
    fd = os.open(path, os.O_RDONLY)
    r, w = os.pipe()
    stale = seen = 0
    while not stop[0]:
        size = os.fstat(fd).st_size
        if not size:
            continue
        # in the range that is being written, or near the end
        pos, n = struct.unpack("QQ", stop[8:24])
        if rnd.random() < 0.8:
            off = (pos + rnd.randrange(max(n, 1))) & -PAGE
        else:
            off = max(0, (size - rnd.randrange(8 * CS)) & -PAGE)
        n = 4 * max(CS, PAGE)
        os.posix_fadvise(fd, off, n, os.POSIX_FADV_DONTNEED)
        if kind == "mmap":
            n = min(n, os.fstat(fd).st_size - off)
            if n <= 0:              # a short write took the size back
                continue
            try:
                m = mmap.mmap(fd, n, prot=mmap.PROT_READ, offset=off)
            except ValueError:
                continue
            b = m[:]
            m.close()
        elif kind == "pread":
            b = os.pread(fd, n, off)
        else:
            got = os.splice(fd, w, min(n, 65536), offset_src=off)
            b = os.read(r, got) if got else b""
        seen += len(b)
        stale += b.count(b"\x5a")
        if stale:
            print(f"FAIL: {kind} reader saw {stale} bytes of old data near {off}")
            os._exit(1)
    os._exit(0 if seen else 2)


def blocked_append():
    """Read the clusters of an append that waits for its source page."""
    name = f"{mnt}/blocked"
    n = 4 * max(CS, PAGE)
    fd = os.open(name, os.O_CREAT | os.O_RDWR | os.O_DIRECT, 0o644)
    ok = mmap.mmap(-1, n)
    ok.write(b"\x11" * n)
    os.pwrite(fd, ok, 0)
    src = libc.mmap(None, n, 3, 0x22, -1, 0)
    uffd = libc.syscall(323, os.O_CLOEXEC)
    fcntl.ioctl(uffd, 0xc018aa3f, struct.pack("QQQ", 0xaa, 0, 0))
    fcntl.ioctl(uffd, 0xc020aa00, struct.pack("QQQQ", src, n, 1, 0))
    res = []
    t = threading.Thread(target=lambda: res.append(libc.pwrite(fd, src, n, n)))
    t.start()
    os.read(uffd, 32)           # the write has mapped its clusters now
    size = os.fstat(fd).st_size
    stale = 0
    if size > n:
        with mmap.mmap(fd, n, prot=mmap.PROT_READ, offset=n) as m:
            stale = m[:].count(b"\x5a")
    fill = ctypes.create_string_buffer(b"\x22" * n, n)
    for o in range(0, n, PAGE):
        try:
            fcntl.ioctl(uffd, 0xc028aa03,
                        struct.pack("QQQQq", src + o, ctypes.addressof(fill) + o, PAGE, 0, 0))
        except FileExistsError:
            pass
    t.join()
    os.close(uffd)
    os.close(fd)
    with open(name, "rb") as f:
        good = f.read() == b"\x11" * n + b"\x22" * n
    print(f"blocked append: size {size}, {stale} bytes of old data, wrote {res[0]} of {n}, "
          f"{'right' if good else 'WRONG'} afterwards")
    if stale or not good or res[0] != n:
        print("FAIL: blocked append")
        return 1
    return 0


def mmap_readers(seed):
    """A short write that takes the size back kills an mmap reader: restart it."""
    while True:
        pid = os.fork()
        if not pid:
            reader("mmap", seed)
        st = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
        if st != -signal.SIGBUS or stop[0]:
            os._exit(st if st > 0 else 0)
        seed += 100


bad = blocked_append()
os.close(os.open(path, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o644))
pids = []
for i, kind in enumerate(("mmap", "splice", "mmap", "pread", "mmap")):
    pid = os.fork()
    if not pid:
        if kind == "mmap":
            mmap_readers(i)
        reader(kind, i)
    pids.append(pid)

fd = os.open(path, os.O_WRONLY | os.O_DIRECT)
rnd = random.Random(CS)
BUF = max(8 * CS, 2 << 20)
addr = libc.mmap(None, BUF + PAGE, 3, 0x22, -1, 0)
want = bytearray()
ops = short = gaps = 0
while time.monotonic() < end and len(want) < 500 << 20:
    if len(want) & 511:
        break
    n = 512 * rnd.randrange(1, max(2, 6 * CS // 512))
    if rnd.random() < 0.3:      # long enough for the readers to hit
        n = 512 * rnd.randrange(1, BUF // 512)
    pos = len(want)
    if rnd.random() < 0.1:
        pos += 512 * rnd.randrange(1, 3 * CS // 512 + 2)
        gaps += 1
    data = bytes([1 + ops % 80]) * n
    src = addr
    fault = rnd.random() < 0.1 and n > PAGE
    if fault:       # the last part of the source cannot be read
        keep = PAGE * rnd.randrange(0, (n - 1) // PAGE + 1)
        src = addr + BUF - keep
        libc.mprotect(addr + BUF, PAGE, 0)
        ctypes.memmove(src, data[:keep], keep) if keep else None
    else:
        ctypes.memmove(src, data, n)
    size = os.fstat(fd).st_size
    stop[8:24] = struct.pack("QQ", pos, n)
    r = libc.pwrite(fd, src, n, pos)
    if fault:
        libc.mprotect(addr + BUF, PAGE, 3)
        short += 1
        if r > keep:
            print(f"FAIL: wrote {r} bytes from {keep} readable ones")
            bad = 1
            break
        r = max(r, 0)
    elif r != n:
        print(f"FAIL: pwrite({n}, {pos}) = {r}, errno {ctypes.get_errno()}")
        bad = 1
        break
    now = os.fstat(fd).st_size
    if r:
        want += bytes(pos - len(want)) + data[:r]
    if now != len(want):
        print(f"FAIL: size {now} after writing {r} of {n} bytes at {pos}, was {size}")
        bad = 1
        break
    ops += 1
stop[0] = 1
os.close(fd)
for pid in pids:
    st = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    if st:
        print(f"FAIL: a reader ended with {st}")
        bad = 1
for how in "cache", "disk":
    if how == "disk":
        os.sync()
        with open("/proc/sys/vm/drop_caches", "w") as f:
            f.write("3")
    got = open(path, "rb").read()
    if got != want:
        i = next((i for i, (a, b) in enumerate(zip(got, want)) if a != b), min(len(got), len(want)))
        print(f"FAIL: {how}: wrong at {i}: {got[i:i + 1].hex()} instead of {want[i:i + 1].hex()}")
        bad = 1
print(f"{ops} appends, {gaps} with a gap, {short} with a fault, {len(want) >> 20} MiB")
sys.exit(1 if bad or not ops else 0)
