#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Helper of truncate_shrink_failure.sh (runs in the guest).

usage: truncate_shrink_failure.py FILE CLUSTER run FIRST_NTH
       truncate_shrink_failure.py FILE CLUSTER check

run: steps /proc/thread-self/fail-nth from FIRST_NTH over one shrinking
ftruncate() each, on FILE reset to the same state every time: 8 clusters
of data, a byte pattern, fsynced.  The truncate goes to 2.5 clusters.
Prints one line per attempt with the injected failure's ntfs frames.
Stops at the first attempt whose failure is in the shrink
(ntfs_non_resident_attr_shrink() or __ntfs_attr_truncate_vfs() on the
stack): prints "hit N ERR" (ERR is the errno name, or "ok" when the
truncate returned 0) and exits 0, leaving FILE as that truncate left it.
Prints "sites N" and exits 3 when no attempt up to the last fault site of
the truncate gets there.  Exit 2 on a setup error.

check: after a remount, FILE must open, its size must be the old or the
new one, and the bytes below the new size must hold the pattern.  Prints
"ok SIZE" and exits 0, or "bad: WHY" and exits 1.

For example (in the guest, on a mounted ntfs volume with 4 KiB clusters):
  python3 truncate_shrink_failure.py /mnt/f 4096 run 1
"""
import errno
import os
import re
import sys
import time

if len(sys.argv) < 4 or sys.argv[3] not in ("run", "check") or \
        (sys.argv[3] == "run") != (len(sys.argv) == 5):
    sys.exit(__doc__)
path, cs, mode = sys.argv[1], int(sys.argv[2]), sys.argv[3]
old_size, new_size = 8 * cs, 2 * cs + cs // 2


def pattern(n):
    return bytes((i * 7 + i // 251) & 0xff for i in range(n))


if mode == "check":
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError as e:
        print(f"bad: open: {errno.errorcode.get(e.errno, e.errno)}")
        sys.exit(1)
    size = os.fstat(fd).st_size
    if size not in (old_size, new_size):
        print(f"bad: size {size}, not {old_size} or {new_size}")
        sys.exit(1)
    try:
        data = os.pread(fd, new_size, 0)
    except OSError as e:
        print(f"bad: read: {errno.errorcode.get(e.errno, e.errno)}")
        sys.exit(1)
    if data != pattern(new_size):
        first = next(i for i, (a, b) in
                     enumerate(zip(data + b"\0" * new_size, pattern(new_size)))
                     if a != b)
        print(f"bad: data differs from byte {first}")
        sys.exit(1)
    print(f"ok {size}")
    sys.exit(0)

first = int(sys.argv[4])
NTH = os.open("/proc/thread-self/fail-nth", os.O_RDWR)


def nth(v=None):
    if v is not None:
        os.pwrite(NTH, str(v).encode(), 0)
        return None
    try:
        return int(os.pread(NTH, 32, 0).strip() or 0)
    except OSError:	# the fault fired here, so the truncate did not reach it
        return 1


KMSG = os.open("/dev/kmsg", os.O_RDONLY | os.O_NONBLOCK)


def kmsg_new():
    """The kernel messages since the last call."""
    out = []
    while True:
        try:
            rec = os.read(KMSG, 8192)
        except BlockingIOError:
            return "\n".join(out)
        except BrokenPipeError:	# overwritten records; go on from the next
            continue
        out.append(rec.decode(errors="replace").split(";", 1)[-1])


FRAME = re.compile(r"\b((?:ntfs|__ntfs|truncate)\w*)\+0x")


def frames(trace):
    """The ntfs frames of the stack, innermost first, up to setattr."""
    out = []
    for f in FRAME.findall(trace):
        if f not in out:
            out.append(f)
        if f == "ntfs_setattr":
            break
    return out


def reset(fd):
    os.ftruncate(fd, 0)
    os.pwrite(fd, pattern(old_size), 0)
    try:
        os.fsync(fd)
    except OSError:	# an error the last attempt left
        pass


try:
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    reset(fd)
except OSError as e:
    print(f"setup: {e}")
    sys.exit(2)
for n in range(first, 3000):
    reset(fd)
    os.lseek(KMSG, 0, os.SEEK_END)
    nth(n)
    try:
        os.ftruncate(fd, new_size)
        res = "ok"
    except OSError as e:
        res = errno.errorcode.get(e.errno, str(e.errno))
    left = nth()
    nth(0)
    if left:	# n is past the last fault site of the truncate
        print(f"sites {n - 1}")
        sys.exit(3)
    log = kmsg_new()
    # ntfs_error() lets through 10 messages in 5 s for all of ntfs
    time.sleep(0.6 * log.count("ntfs: "))
    i = log.find("FAULT_INJECTION: forcing a failure")
    fr = frames(log[i:]) if i >= 0 else []
    hit = any(f in fr for f in ("ntfs_non_resident_attr_shrink",
                                "__ntfs_attr_truncate_vfs"))
    print(f"fail-nth {n}: ftruncate {res}{' [shrink]' if hit else ''}: "
          f"{' < '.join(fr) or '-'}")
    if hit:
        os.close(fd)
        print(f"hit {n} {res}")
        sys.exit(0)
print("sites 3000+")
sys.exit(3)
