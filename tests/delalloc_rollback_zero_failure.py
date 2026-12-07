#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Helper of delalloc_rollback_zero_failure.sh (runs in the guest).

usage: delalloc_rollback_zero_failure.py FILE CLUSTER CASE FIRST_NTH

Steps /proc/thread-self/fail-nth from FIRST_NTH over one failed buffered
write each, on FILE reset to the same state every time, until the injected
failure lands in the zeroing that ntfs_write_rollback() does through
ntfs_zero_range_unkillable().  Prints "hit N" and exits 0 then, leaving
FILE as that write left it; prints "sites N" and exits 3 when no attempt
up to the last fault site of the write gets there.  Exit 2 on a setup
error.

CASE "inside": FILE has 16 clusters of holes (ftruncate), initialized size
0; the write covers [2.5, 6.5) clusters from an unmapped buffer, so it
fails with EFAULT after ->iomap_begin() made [2, 7) delalloc and zeroed the
head of cluster 2 and the tail of cluster 6.  CASE "extending": the same
write on a file of 4 clusters, so it also moves the end of file.

For example (in the guest, on a mounted ntfs volume with 4 KiB clusters):
  python3 delalloc_rollback_zero_failure.py /mnt/f 4096 inside 1
"""
import ctypes, errno, os, sys, time

if len(sys.argv) != 5 or sys.argv[3] not in ("inside", "extending"):
    sys.exit(__doc__)
path, cs, case, first = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
size = (16 if case == "inside" else 4) * cs
off = 2 * cs + cs // 2
length = 4 * cs

libc = ctypes.CDLL(None, use_errno=True)
libc.pwrite.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long]
libc.pwrite.restype = ctypes.c_ssize_t

NTH = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
def nth(v=None):
    if v is not None:
        os.pwrite(NTH, str(v).encode(), 0)
        return
    try:
        return int(os.pread(NTH, 32, 0).strip() or 0)
    except OSError:	# the fault fired here, so the write did not reach it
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

def in_rollback_zeroing(trace):
    """The injected failure's stack is the rollback's iomap_zero_range():
    under the write, but not under the copy (iomap_file_buffered_write(),
    which also covers ->iomap_end()) or the zeroing before the copy
    (ntfs_extend_initialized_size()), nor under the expansion of the
    attribute.  ntfs_write_rollback() is static and
    may be inlined into ntfs_file_write_iter()."""
    return ("iomap_zero_range" in trace and "ntfs_file_write_iter" in trace
            and "iomap_file_buffered_write" not in trace
            and "ntfs_extend_initialized_size" not in trace
            and "ntfs_attr_expand" not in trace
            and "ntfs_expand_for_write" not in trace)

fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
for n in range(first, 3000):
    # drop what the last attempt left, then holes up to size
    os.ftruncate(fd, 0)
    os.ftruncate(fd, size)
    try:
        os.fsync(fd)
    except OSError:	# an error the last attempt left
        pass
    os.lseek(KMSG, 0, os.SEEK_END)
    nth(n)
    r = libc.pwrite(fd, 4096, length, off)	# 4096: an unmapped address
    e = ctypes.get_errno() if r < 0 else 0
    left = nth()
    nth(0)
    if left:	# n is past the last fault site of the write
        print(f"sites {n - 1}")
        sys.exit(3)
    log = kmsg_new()
    # ntfs_error() lets through 10 messages in 5 s for all of ntfs
    time.sleep(0.6 * log.count("ntfs: "))
    i = log.find("FAULT_INJECTION: forcing a failure")
    trace = log[i:] if i >= 0 else ""
    if not in_rollback_zeroing(trace):
        continue
    frames = [l.strip() for l in trace.splitlines()
              if any(s in l for s in ("iomap_zero_range", "ntfs_zero_range",
                                      "ntfs_write_rollback", "ntfs_file_write_iter"))]
    print(f"fail-nth {n}: pwrite returned {r}"
          f"{' (' + errno.errorcode.get(e, str(e)) + ')' if e else ''};"
          f" stack: {' < '.join(frames)}")
    os.close(fd)
    print(f"hit {n}")
    sys.exit(0)
print("sites 3000+")
sys.exit(3)
