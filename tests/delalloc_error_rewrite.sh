# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): one failed writeback must not
# make all later writes to the file go to the disk twice.
#
# When writeback cannot allocate a cluster (ENOMEM), the cluster stays delalloc
# over clean folios, so writeback has to zero it on disk if it allocates it
# later.  A flag for the whole inode did that for every cluster allocated from
# then on, and it was never cleared, because the failed cluster stays delalloc.
# For each of $CLUSTERS larger than a sector: write one cluster and fsync()
# with /proc/thread-self/fail-nth set so that the allocation fails, then write
# 64 MiB after it, fsync(), and count the sectors written to the loop device.
# The same without the failure is the reference: 1.25 times that is a FAIL.
# Afterwards insert a range before the failed cluster, write a block of it and
# check that no old data shows up.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
#
# Example:
#   CLUSTERS="4096 65536" tests/run_guest_script.sh BUILD WORK tests/delalloc_error_rewrite.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 2 > /sys/kernel/debug/$f/verbose	# 2: with the stack trace
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo N > /sys/kernel/debug/fail_page_alloc/ignore-gfp-highmem
IMG=/mnt/rewrite.img
for cs in $CLUSTERS; do
	tag="error rewrite c$cs"
	if [ "$cs" -le 512 ]; then
		echo "SKIP: $tag: the cluster is a single block"
		continue
	fi
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	dev=$(awk -v m="$M" '$2 == m { print $1 }' /proc/mounts)
	if python3 - "$M" "$cs" "${dev#/dev/}" <<'PY'; then echo "PASS: $tag"; else fail "$tag"; fi
import ctypes, errno, os, sys
mnt, cs, dev = sys.argv[1], int(sys.argv[2]), sys.argv[3]
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long, ctypes.c_long]
FALLOC_FL_INSERT_RANGE = 0x20
MB = 1 << 20

# old disk contents everywhere: fill the free space with 0x5a, then free it
fill = os.path.join(mnt, "fill")
fd = os.open(fill, os.O_WRONLY | os.O_CREAT, 0o644)
try:
    while True:
        os.write(fd, b"\x5a" * MB)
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
    except OSError:	# the fault fired here, so fsync() did not reach it
        return 1

def sectors():
    with open(f"/sys/block/{dev}/stat") as f:
        return int(f.read().split()[6])

def stream(name, n):
    """Write a cluster, fail its writeback at fault site n, write 64 MiB more."""
    fd = os.open(os.path.join(mnt, name), os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    os.write(fd, b"\x5c" * cs)
    err = 0
    if n:
        nth(n)
    try:
        os.fsync(fd)
    except OSError as e:
        err = e.errno
    left = nth() if n else 0
    nth(0)
    if left or (n and not err):
        os.close(fd)
        return None, bool(left)
    old = sectors()
    for _ in range(64):
        os.write(fd, b"\xab" * MB)
    os.fsync(fd)
    used = sectors() - old
    # The failed cluster can still be delalloc, now at another place.
    bad = 0
    if n:
        if libc.fallocate(fd, FALLOC_FL_INSERT_RANGE, 0, 16 * 65536):
            print(f"FAIL: insert range: {os.strerror(ctypes.get_errno())}")
            bad = 1
        at = 16 * 65536
        for o in range(0, cs, 4096):
            os.pwrite(fd, b"\xcd" * 512, at + o)
        os.fsync(fd)
        with open("/proc/sys/vm/drop_caches", "w") as f:
            f.write("3")
        bad += os.pread(fd, cs, at).count(b"\x5a")
        if bad:
            print(f"FAIL: fail-nth {n}: {bad} old bytes in the failed cluster")
    os.close(fd)
    return (used, bad), False

ref = stream("ref", 0)[0][0]
hits = fails = 0
worst = 0
for n in range(1, 400):
    got, end = stream("f", n)
    if end:
        break
    if got:
        hits += 1
        worst = max(worst, got[0])
        fails += bool(got[1]) + (got[0] > ref * 1.25)
    if hits == 8:
        break
print(f"64 MiB wrote {ref // 2048} MiB, after a failure up to {worst // 2048} MiB, {hits} failures")
if not hits:
    print("FAIL: no injected failure made fsync() fail")
if worst > ref * 1.25:
    print(f"FAIL: writes after a failure go to the disk {worst / ref:.1f} times")
sys.exit(1 if fails or not hits else 0)
PY
	umount "$M"
	run_ntfsck $IMG "error-rewrite-c$cs"
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
