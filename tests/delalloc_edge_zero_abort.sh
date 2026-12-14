#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a buffered write into a hole
# below initialized_size whose ->iomap_begin() cannot finish zeroing the
# cluster around it, followed by a second write into the same cluster.
#
# ->iomap_begin() makes the hole an LCN_DELALLOC run and zeroes the rest of
# the cluster in the page cache before anything is copied.  When that
# zeroing stops part way (ENOMEM, or a fatal signal), the error path punches
# out only clusters without a dirty folio, so the cluster stays delalloc with
# its first folios zeroed and dirty and the rest not in the page cache.  A
# second write that starts inside the first missing folio then maps the
# cluster as delalloc, not as a hole, and zeroes nothing.  The blocks of that
# folio in front of the write stay clean, writeback allocates the cluster
# without zeroing it and writes only the dirty blocks, and those blocks read
# back what the disk held before.
#
# For each of $CLUSTERS larger than a page: free space filled with 0x5a and
# freed again, a file of 16 clusters of 0x11 with cluster 4 punched out.
# pwrite() of 512 bytes at the start of cluster 4 with
# /proc/thread-self/fail-nth set to 1, 2, 3, ... until the write no longer
# reaches the injected failure.  An attempt counts when its failure has
# iomap_zero_range() under the write's ->iomap_begin() in the stack trace and
# the write failed.  Then pwrite() of 0xab from 1 KiB into the first page of
# the cluster that is not in the page cache (mincore) to the end of the cluster,
# fsync(), drop_caches, and the cluster must read as zeroes up to the second
# write and 0xab from there.
#
# Expected: FAIL on ntfs-next and delalloc v8 (old bytes in front of the
# second write), PASS once the zeroing cannot leave a partly zeroed cluster.
#
# Example:
#   CLUSTERS="16384 65536" tests/run_guest_script.sh BUILD WORK tests/delalloc_edge_zero_abort.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 2 > /sys/kernel/debug/$f/verbose	# 2: with the stack trace
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
# page cache folios are GFP_HIGHUSER_MOVABLE, which fail_page_alloc skips
# by default
echo N > /sys/kernel/debug/fail_page_alloc/ignore-gfp-highmem
IMG=/mnt/edgezero.img
PAGE=$(getconf PAGESIZE)
for cs in $CLUSTERS; do
	tag="edge zero abort c$cs"
	if [ "$cs" -le "$PAGE" ]; then
		echo "SKIP: $tag: the cluster is not larger than a page"
		continue
	fi
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if python3 - "$M" "$cs" <<'PY'; then echo "PASS: $tag"; else fail "$tag"; fi
import ctypes, errno, mmap, os, re, sys, time
mnt, cs = sys.argv[1], int(sys.argv[2])
PAGE = mmap.PAGESIZE
path = os.path.join(mnt, "f")
size = 16 * cs
cl = 4 * cs		# the cluster under test
libc = ctypes.CDLL(None, use_errno=True)
libc.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p]
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]
libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
FALLOC_FL_KEEP_SIZE, FALLOC_FL_PUNCH_HOLE = 1, 2
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long, ctypes.c_long]

# old disk contents everywhere: fill the free space with 0x5a, then free it
fill = os.path.join(mnt, "fill")
fd = os.open(fill, os.O_WRONLY | os.O_CREAT, 0o644)
chunk = b"\x5a" * (1 << 20)
try:
    while True:
        os.write(fd, chunk)
except OSError as e:
    if e.errno != errno.ENOSPC:
        raise
os.fsync(fd)
os.close(fd)
os.unlink(fill)
os.sync()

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

def resident(fd):
    """Which pages of the cluster under test are in the page cache."""
    addr = libc.mmap(None, cs, mmap.PROT_READ, mmap.MAP_SHARED, fd, cl)
    if addr in (None, ctypes.c_void_p(-1).value):
        sys.exit("mmap failed")
    vec = ctypes.create_string_buffer(cs // PAGE)
    if libc.mincore(addr, cs, vec):
        sys.exit("mincore failed")
    libc.munmap(addr, cs)
    return [b & 1 for b in vec.raw]

def drop_caches():
    os.sync()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")

hits = bad = 0
for n in range(1, 2000):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    os.write(fd, b"\x11" * size)
    os.fsync(fd)
    if libc.fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, cl, cs):
        sys.exit(f"punch failed: {os.strerror(ctypes.get_errno())}")
    os.fsync(fd)
    os.close(fd)
    drop_caches()
    fd = os.open(path, os.O_RDWR)
    os.lseek(KMSG, 0, os.SEEK_END)
    nth(n)
    try:
        os.pwrite(fd, b"\x22" * 512, cl)
        err = 0
    except OSError as e:
        err = e.errno
    left = nth()
    nth(0)
    if left:	# n is past the last fault site of the write
        os.close(fd)
        break
    log = kmsg_new()
    i = log.find("FAULT_INJECTION: forcing a failure")
    trace = log[i:] if i >= 0 else ""
    if not err or "iomap_zero_range" not in trace or \
            not re.search(r"ntfs_write\w*iomap_begin", trace):
        os.close(fd)
        continue
    res = resident(fd)
    k = res.index(0) if 0 in res else len(res)
    hits += 1
    start = cl + min(k, len(res) - 1) * PAGE + 1024
    os.pwrite(fd, b"\xab" * (cl + cs - start), start)
    os.fsync(fd)
    os.close(fd)
    drop_caches()
    fd = os.open(path, os.O_RDONLY)
    data = os.pread(fd, cs, cl)
    os.close(fd)
    want = b"\0" * (start - cl) + b"\xab" * (cl + cs - start)
    if data != want:
        first = next(j for j in range(cs) if data[j] != want[j])
        print(f"FAIL: fail-nth {n}: {k} of {len(res)} pages zeroed; byte "
              f"{first} of the cluster is {data[first]:#x}, want "
              f"{want[first]:#x} (second write from byte {start - cl})")
        bad += 1
    else:
        print(f"fail-nth {n}: {k} of {len(res)} pages zeroed, cluster reads back right")
print(f"{n - 1} fault sites in the write, {hits} of them in the zeroing")
if not hits:
    print("FAIL: no injected failure reached iomap_zero_range() under ->iomap_begin()")
sys.exit(1 if bad or not hits else 0)
PY
	umount "$M"
	run_ntfsck $IMG "edgezero-c$cs"
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
