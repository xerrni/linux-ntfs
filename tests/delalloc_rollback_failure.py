#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Helper of delalloc_rollback_failure.sh (runs in the guest).

usage: delalloc_rollback_failure.py FILE CLUSTER CASE FIRST_NTH

Steps /proc/thread-self/fail-nth from FIRST_NTH over one failed buffered
write each, on FILE reset to the same state every time, and prints one
line per attempt with the injected failure's ntfs and iomap frames.  Stops
at the first attempt whose failure is in ntfs_write_rollback() (the write's
stack, but neither the copy nor the size updates before it): prints
"hit N KIND" and exits 0, leaving FILE as that write left it.  KIND is
"zero" (its iomap_zero_range()), "init" (ntfs_attr_set_initialized_size())
or "other".  Prints "sites N" and exits 3 when no attempt up to the last
fault site of the write gets there.  Exit 2 on a setup error.

CASE "inside": FILE has 16 clusters of holes (ftruncate) and initialized
size 0, and the write covers [2.5, 6.5) clusters from an unmapped buffer.
It fails with EFAULT after ->iomap_begin() made [2, 7) delalloc and
zeroed the head of cluster 2 and the tail of cluster 6; the rollback
zeroes [2.5, 6.5) clusters.  CASE "past_eof": FILE holds 4 clusters of
data, and the write covers [5.5, 7.5) clusters, so ->iomap_begin() zeroes
the head of cluster 5, past the old end of file; the rollback drops that
folio and moves the initialized size back to 4 clusters.

For example (in the guest, on a mounted ntfs volume with 4 KiB clusters):
  python3 delalloc_rollback_failure.py /mnt/f 4096 inside 1
"""
import ctypes, errno, os, re, sys, time

if len(sys.argv) != 5 or sys.argv[3] not in ("inside", "past_eof"):
    sys.exit(__doc__)
path, cs, case, first = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
if case == "inside":
    off, length = 2 * cs + cs // 2, 4 * cs
else:
    off, length = 5 * cs + cs // 2, 2 * cs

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

FRAME = re.compile(r"\b((?:ntfs|iomap|__ntfs|__iomap|truncate|filemap)\w*)\+0x")
def frames(trace):
    """The ntfs, iomap and page cache frames of the stack, innermost first,
    up to the write system call."""
    out = []
    for f in FRAME.findall(trace):
        if f not in out:
            out.append(f)
        if f == "ntfs_file_write_iter":
            break
    return out

# ntfs_write_rollback() is static and may be inlined into
# ntfs_file_write_iter(), so a failure is in the rollback when the write is
# on the stack but nothing that runs before it.
BEFORE = ("iomap_file_buffered_write", "ntfs_extend_initialized_size",
          "ntfs_attr_expand", "ntfs_expand_for_write", "ntfs_file_modified",
          "ntfs_set_volume_flags")
def kind(fr):
    if "ntfs_file_write_iter" not in fr or any(b in fr for b in BEFORE):
        return None
    if "iomap_zero_range" in fr:
        return "zero"
    if "ntfs_attr_set_initialized_size" in fr:
        return "init"
    return "other"

def reset(fd):
    os.ftruncate(fd, 0)
    if case == "inside":
        os.ftruncate(fd, 16 * cs)
    else:
        os.pwrite(fd, b"\x01" * (4 * cs), 0)
    try:
        os.fsync(fd)
    except OSError:	# an error the last attempt left
        pass

fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
for n in range(first, 3000):
    reset(fd)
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
    fr = frames(log[i:]) if i >= 0 else []
    k = kind(fr)
    print(f"fail-nth {n}: pwrite {r}"
          f"{' ' + errno.errorcode.get(e, str(e)) if e else ''}"
          f"{' [rollback ' + k + ']' if k else ''}: {' < '.join(fr) or '-'}")
    if k:
        os.close(fd)
        print(f"hit {n} {k}")
        sys.exit(0)
print("sites 3000+")
sys.exit(3)
