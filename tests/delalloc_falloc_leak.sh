# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): fallocate() over a range that
# is still delayed allocation must give back its reservation.
#
# When writeback fails to allocate a cluster (ENOMEM), its folios are clean
# but the cluster stays delalloc, with its reservation. Punching the range or
# collapsing it dropped the delalloc run without giving the reservation back,
# so statfs() showed less free space until the volume was unmounted.
# For each of $CLUSTERS and for punch, collapse and truncate: write eight
# clusters and fsync() with /proc/thread-self/fail-nth set to 1, 2, 3, ...
# until fsync() no longer reaches the injected failure. After each failed
# fsync() run the operation over the clusters, unlink the file, and compare the
# free clusters of statfs() with those before. A check only at the end can
# miss the leak: on ntfs-next the next failure, in ntfs_cluster_alloc(), gives
# back one page of clusters too many, which hides the page lost before it.
# The last comparison is with the free clusters after a remount.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
#
# Example:
#   CLUSTERS="4096 65536" tests/run_guest_script.sh BUILD WORK tests/delalloc_falloc_leak.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 2 > /sys/kernel/debug/$f/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo N > /sys/kernel/debug/fail_page_alloc/ignore-gfp-highmem
IMG=/mnt/falloc-leak.img
bfree() { sync; stat -f -c %f "$M"; }
for cs in $CLUSTERS; do
	for op in punch collapse truncate; do
		tag="falloc leak $op c$cs"
		mark "$tag"
		rm -f $IMG; truncate -s 64M $IMG
		mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
		mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
		python3 - "$M" "$cs" "$op" <<'PY'
import ctypes, os, sys
mnt, cs, op = sys.argv[1], int(sys.argv[2]), sys.argv[3]
unit = max(cs, 4096)
size = 32 * unit
at, n = 8 * unit, 8 * unit
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long, ctypes.c_long]
NTH = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
def free():
    os.sync()
    return os.statvfs(mnt).f_bfree
def attempt(nth):
    path = f"{mnt}/f"
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    os.ftruncate(fd, size)
    os.pwrite(fd, b"e", size - 1)
    os.fsync(fd)
    os.pwrite(fd, b"\x5c" * n, at)
    os.pwrite(NTH, str(nth).encode(), 0)
    err = 0
    try:
        os.fsync(fd)
    except OSError as e:
        err = e.errno
    try:
        left = int(os.pread(NTH, 32, 0).strip() or 0)
    except OSError:
        left = 0
    os.pwrite(NTH, b"0", 0)
    if err:
        if op == "truncate":
            os.ftruncate(fd, 0)
        elif libc.fallocate(fd, 3 if op == "punch" else 8, at, n):
            sys.exit(f"{op}: {os.strerror(ctypes.get_errno())}")
    os.close(fd)
    os.unlink(path)
    return err, left
attempt(100000)                 # the first file can grow the MFT
start = free()
hits = wrong = 0
for i in range(1, 2000):
    err, left = attempt(i)
    hits += bool(err)
    now = free()
    if now != start:
        wrong += 1
        print(f"site {i}: errno {err}, free clusters {now - start:+d}")
        start = now
    if left:
        break
print(f"{i - 1} fault sites in fsync(), {hits} made it fail, {wrong} changed the free space")
sys.exit(1 if not hits else 2 if wrong else 0)
PY
		rc=$?
		a=$(bfree)
		umount "$M"
		mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag remount"; continue; }
		b=$(bfree)
		umount "$M"
		run_ntfsck $IMG "falloc-leak-$op-c$cs"
		if [ $rc = 2 ]; then fail "$tag: a failed writeback changed the free space"
		elif [ $rc != 0 ]; then fail "$tag: no fault hit"
		elif [ "$a" = "$b" ]; then echo "PASS: $tag (free $a)"
		else fail "$tag: $((b - a)) clusters lost until unmount (statfs $a, after remount $b)"; fi
	done
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
