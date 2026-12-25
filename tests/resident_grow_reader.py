#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Move a small file out of its MFT record while others drop its page cache.

    resident_grow_reader.py DIR SECONDS write|direct|truncate|falloc|stream|strunc

"stream" writes the named stream f:s with NTFS_IOC_STREAM_WRITE, "strunc" calls
ftruncate() on it. They need the mount option streams_interface=windows. Run by resident_grow_reader.sh, which
says what it is about.
Example: resident_grow_reader.py /mnt/m 3 write
"""
import collections
import errno
import fcntl
import mmap
import os
import struct
import sys
import time

base, secs, op = f"{sys.argv[1]}/f-{sys.argv[3]}", float(sys.argv[2]), sys.argv[3]
os.close(os.open(base, os.O_CREAT | os.O_RDWR, 0o644))
path = base + ":s" if op in ("stream", "strunc") else base
fd = os.open(path, os.O_CREAT | os.O_RDWR | (os.O_DIRECT if op == "direct" else 0), 0o644)
bfd = os.open(base, os.O_RDWR)
buf = mmap.mmap(-1, 4096)
buf.write(b"\x11" * 4096)
# The stream shares the MFT record with its file: 512 bytes may not fit in it.
HEAD, END = 512 if op == "direct" else 128, 2048
stop = mmap.mmap(-1, 4096)
os.pwrite(fd, buf, 0)
rfd = os.open(path, os.O_RDONLY)
m = mmap.mmap(rfd, 4096, prot=mmap.PROT_READ)
pids = []
for i in range(4):
    pid = os.fork()
    if not pid:
        if i > 1:           # page faults lock the folio, too
            r, w = os.pipe()
            while not stop[0]:
                try:
                    m.madvise(mmap.MADV_DONTNEED)
                    os.write(w, memoryview(m)[:1])      # EFAULT past the end, not SIGBUS
                    os.read(r, 1)
                except OSError:
                    pass
            os._exit(0)
        while not stop[0]:
            os.posix_fadvise(rfd, 0, 4096, os.POSIX_FADV_DONTNEED)
            os.pread(rfd, 4096, 0)
        os._exit(0)
    pids.append(pid)


def grow():
    if op in ("truncate", "strunc"):
        os.ftruncate(fd, END)
    elif op == "falloc":
        os.posix_fallocate(fd, 0, END)
    elif op == "stream":
        # struct ntfs_stream: offset, length, returned, name_len, flags, reserved
        arg = bytearray(struct.pack("=QQQIIQ", HEAD, END - HEAD, 0, 1, 0, 0) +
                        b"s" + b"\x11" * (END - HEAD))
        fcntl.ioctl(bfd, 0xc028ef02, arg, True)
        n = struct.unpack_from("=Q", arg, 16)[0]
        if n != END - HEAD:
            errors[f"short write of {n}"] += 1
    else:
        n = os.pwrite(fd, memoryview(buf)[:END - HEAD], HEAD)
        if n != END - HEAD:
            errors[f"short write of {n}"] += 1


end = time.monotonic() + secs
tries = 0
errors = collections.Counter()
while time.monotonic() < end:
    os.ftruncate(fd, 0)             # resident again
    os.pwrite(fd, memoryview(buf)[:HEAD], 0)
    tries += 1
    try:
        grow()
        size = os.fstat(fd).st_size
        if size != END:
            errors[f"size {size}"] += 1
    except OSError as e:
        errors[errno.errorcode[e.errno]] += 1
stop[0] = 1
for pid in pids:
    os.waitpid(pid, 0)
want = b"\x11" * HEAD + (b"\0" if op in ("truncate", "strunc", "falloc") else b"\x11") * (END - HEAD)
if not errors and open(path, "rb").read() != want:
    errors["wrong data at the end"] += 1
print(f"{op}: {tries} tries, failed: {sum(errors.values())} {dict(errors) or ''}")
sys.exit(1 if errors or not tries else 0)
