# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a cluster that writeback failed
# to allocate must not show old disk contents after a later small write.
#
# When the cluster allocation of writeback fails (ENOMEM), iomap leaves the
# folios clean while the cluster stays delalloc.  The data is lost and fsync()
# says so.  A later write into one block of each page finds a delalloc run,
# not a hole, and dirties only that block, so writeback allocated the cluster
# without zeroing it and wrote those blocks: the others showed what the
# cluster held before, data of deleted files.
# For each of $CLUSTERS larger than a sector: fill the free space with 0x5a
# and free it, write a file of 0x11 and punch out one cluster.  Write 0x5c
# into it and fsync() with /proc/thread-self/fail-nth set to 1, 2, 3, ...
# until fsync() no longer reaches the injected failure.  When fsync() failed,
# write 512 bytes of 0xab at the start of each page of the cluster, fsync(),
# drop_caches, and read the cluster: it may hold 0xab where it was written
# last, and 0x5c or zeroes elsewhere, nothing else.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
#
# Example:
#   CLUSTERS="4096 65536" tests/run_guest_script.sh BUILD WORK tests/delalloc_writeback_error.sh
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
IMG=/mnt/wberror.img
for cs in $CLUSTERS; do
	tag="writeback error c$cs"
	if [ "$cs" -le 512 ]; then
		echo "SKIP: $tag: the cluster is a single block"
		continue
	fi
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if python3 - "$M" "$cs" <<'PY'; then echo "PASS: $tag"; else fail "$tag"; fi
import ctypes, errno, mmap, os, sys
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

def drop_caches():
    os.sync()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")

later = range(0, cs, PAGE)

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
    os.pwrite(fd, b"\x5c" * cs, cl)
    nth(n)
    try:
        os.fsync(fd)
        err = 0
    except OSError as e:
        err = e.errno
    left = nth()
    nth(0)
    if left:	# n is past the last fault site of fsync()
        os.close(fd)
        break
    if not err:
        os.close(fd)
        continue
    hits += 1
    for o in later:
        os.pwrite(fd, b"\xab" * 512, cl + o)
    os.fsync(fd)
    drop_caches()
    got = os.pread(fd, cs, cl)
    os.close(fd)
    old = [i for i, g in enumerate(got)
           if g not in ((0xab,) if i % PAGE < 512 else (0, 0x5c))]
    if old:
        print(f"FAIL: fail-nth {n}: fsync failed with {errno.errorcode[err]};"
              f" {len(old)} wrong bytes in the cluster, the first at {old[0]}"
              f" is {got[old[0]]:#x}")
        bad += 1
print(f"{n - 1} fault sites in fsync(), {hits} made it fail, {bad} bad")
if not hits:
    print("FAIL: no injected failure made fsync() fail")
sys.exit(1 if bad or not hits else 0)
PY
	umount "$M"
	run_ntfsck $IMG "wberror-c$cs"
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
