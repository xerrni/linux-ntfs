# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a cluster that a failed write
# left partly filled must not show old disk contents after later writes.
#
# A short buffered write into a hole zeroes the rest of the cluster its copy
# stopped in.  When that fails (ENOMEM), the cluster stays delalloc with only
# its first page(s) dirty.  Later writes into it find a delalloc run, not a
# hole, so nothing zeroes around them.  Once they have dirtied one block of
# every page, writeback saw only dirty pages, allocated the cluster without
# zeroing it and wrote the dirty blocks: the others showed what the cluster
# held before, data of deleted files.
# For each of $CLUSTERS larger than a page: fill the free space with 0x5a and
# free it, write a file and punch out one cluster.  pwrite() a whole cluster
# into the hole from a buffer whose readable part ends 5096 bytes in, with
# /proc/thread-self/fail-nth set to 1, 2, 3, ... until the write no longer
# reaches the injected failure.  When ntfs logged "Failed to zero", write 512
# bytes of 0xab at the start of each page after the copy, fsync(),
# drop_caches, and read the cluster: everything else must be zeroes.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
#
# Example:
#   CLUSTERS="16384 65536" tests/run_guest_script.sh BUILD WORK tests/delalloc_partial_cluster.sh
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
IMG=/mnt/partial.img
PAGE=$(getconf PAGESIZE)
for cs in $CLUSTERS; do
	tag="partial cluster c$cs"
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

def drop_caches():
    os.sync()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")

# source buffer: COPY readable bytes, then a PROT_NONE page
copy = PAGE + 1000
m = mmap.mmap(-1, 3 * PAGE)
base = ctypes.addressof(ctypes.c_char.from_buffer(m))
libc.pwrite.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long]
libc.pwrite.restype = ctypes.c_ssize_t
libc.mprotect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
start = base + 2 * PAGE - copy
ctypes.memset(start, 0x5c, copy)
if libc.mprotect(base + 2 * PAGE, PAGE, 0):
    sys.exit("mprotect failed")
want = bytearray(cs)
want[:copy] = b"\x5c" * copy
later = range(2 * PAGE, cs, PAGE)
for o in later:
    want[o:o + 512] = b"\xab" * 512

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
    os.lseek(KMSG, 0, os.SEEK_END)
    nth(n)
    r = libc.pwrite(fd, start, cs, cl)
    left = nth()
    nth(0)
    if left:	# n is past the last fault site of the write
        os.close(fd)
        break
    log = kmsg_new()
    time.sleep(0.6 * log.count("ntfs: "))	# ntfs_error() is rate limited
    if "Failed to zero [" not in log:
        os.close(fd)
        continue
    hits += 1
    for o in later:
        os.pwrite(fd, b"\xab" * 512, cl + o)
    try:
        os.fsync(fd)	# reports the failed zeroing
    except OSError:
        pass
    os.fsync(fd)
    drop_caches()
    got = os.pread(fd, cs, cl)
    os.close(fd)
    # 0x5a from the free space, or 0x11 when the punched cluster is reused
    old = sum(g != w and g in (0x5a, 0x11) for g, w in zip(got, want))
    if got != bytes(want):
        diff = next(i for i in range(cs) if got[i] != want[i])
        print(f"FAIL: fail-nth {n}: pwrite returned {r}; {old} bytes of the"
              f" cluster hold old disk contents, first difference at {diff}")
        bad += 1
    else:
        print(f"fail-nth {n}: pwrite returned {r}, the cluster is right")
print(f"{n - 1} fault sites in the write, {hits} failed the zeroing, {bad} bad")
if not hits:
    print("FAIL: no injected failure made ntfs fail to zero the rest of the cluster")
sys.exit(1 if bad or not hits else 0)
PY
	umount "$M"
	run_ntfsck $IMG "partial-c$cs"
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
