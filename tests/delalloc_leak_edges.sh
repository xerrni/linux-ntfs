# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): two failed buffered writes
# whose delayed-allocation reservation must not outlive them. Each case runs
# on a fresh volume, fails one write, then checks that f_bfree after sync
# equals a fresh mount's count ("leak N" on failure, N in clusters) and that
# ntfsck -n is clean.
#   eofsplit  clusters of 1 KiB and 2 KiB (smaller than a page): a file of
#             2560 bytes with no clusters, initialized to its size by a
#             shared writable mmap, page 0 cached clean, then a write of
#             [200, 2560) from an unmapped buffer. ->iomap_begin() zeroes the
#             head of cluster 0, so page 0 holds a dirty block and the clean
#             cached blocks of the EOF cluster. iomap may hand that clean
#             cluster to ->punch() in two calls split at EOF; each call
#             rounds inward to whole clusters, so neither releases it.
#   eofshort  the same, with a short copy (the source faults after 100
#             bytes) instead of a write that copies nothing.
#   rollback  every cluster size in $CLUSTERS: an empty file with a
#             KEEP_SIZE preallocation of cluster 2 only (clusters 0 and 1 are
#             holes), then a write of the second half of cluster 1 from an
#             unmapped buffer. ->iomap_begin() makes cluster 1 delalloc and
#             zeroes its first half; the failed write's rollback drops that
#             folio and the size, but keeps the allocation up to the
#             preallocation, so nothing punches cluster 1.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/leak-edges.img
XIO="xfs_io -f"
bfree() { sync; stat -f -c %f "$M"; }
remount_free() {	# fresh count from $Bitmap
	umount "$M" || return 1
	mount -i -t ntfs -o loop $IMG "$M" || return 1
	stat -f -c %f "$M"
}
newvol() {	# newvol CLUSTER
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$1" $IMG >/dev/null 2>&1 &&
		mount -i -t ntfs -o loop $IMG "$M"
}
check_leak() {	# check_leak TAG: f_bfree after sync must equal a fresh mount's
	local a b
	a=$(bfree); b=$(remount_free) || { fail "$1 remount"; return; }
	if [ "$a" = "$b" ]; then echo "PASS: $1 (free $a)"
	else fail "$1: leak $((b - a)) clusters (statfs after sync $a, after remount $b)"; fi
}
efault() {	# efault FILE OFFSET LENGTH: pwrite() from an unmapped buffer must fail
	python3 - "$@" <<'PY'
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
libc.pwrite.restype = ctypes.c_ssize_t
libc.pwrite.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long]
fd = os.open(sys.argv[1], os.O_WRONLY)
r = libc.pwrite(fd, 4096, int(sys.argv[3]), int(sys.argv[2]))	# unmapped address
print("pwrite from a bad buffer:", r, os.strerror(ctypes.get_errno()))
sys.exit(0 if r < 0 else 1)
PY
}
shortcopy() {	# shortcopy FILE OFFSET LENGTH VALID: pwrite() whose source faults after VALID bytes
	python3 - "$@" <<'PY'
import ctypes, mmap, os, sys
libc = ctypes.CDLL(None, use_errno=True)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int,
                      ctypes.c_int, ctypes.c_long]
libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
libc.pwrite.restype = ctypes.c_ssize_t
libc.pwrite.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long]
pg = mmap.PAGESIZE
off, n, valid = int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
size = -(-valid // pg) * pg
buf = libc.mmap(None, size + pg, mmap.PROT_READ | mmap.PROT_WRITE,
                mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS, -1, 0)
libc.munmap(buf + size, pg)
src = buf + size - valid
ctypes.memset(src, 0xab, valid)
fd = os.open(sys.argv[1], os.O_RDWR)
r = libc.pwrite(fd, src, n, off)
print("pwrite whose source faults after %d bytes:" % valid, r)
sys.exit(r != valid)
PY
}
blocks() { stat -c %b "$1"; }	# 512-byte units

run_case() {	# run_case CASE CLUSTER
	local case=$1 cs=$2 tag="$1 c$2" f
	mark "$tag"
	newvol "$cs" || { fail "$tag mkntfs/mount"; return; }
	f=$M/f
	case $case in
	eofsplit|eofshort)
		# initialized_size = i_size = 2560, no cluster allocated
		$XIO -c "truncate 2560" -c "mmap -w 0 2560" -c munmap "$f"
		[ "$(blocks "$f")" = 0 ] || fail "$tag setup: $(blocks "$f") blocks allocated"
		xfs_io -c "pread -q 0 4096" "$f"	# page 0 cached, clean
		if [ "$case" = eofsplit ]; then
			efault "$f" 200 2360 || fail "$tag: write from a bad buffer did not fail"
		else
			shortcopy "$f" 0 2560 100 || fail "$tag: the write was not 100 bytes"
		fi ;;
	rollback)
		$XIO -c "falloc -k $((2 * cs)) $cs" "$f"
		[ $(($(blocks "$f") * 512)) -ge "$cs" ] ||
			fail "$tag setup: preallocation not allocated ($(blocks "$f") blocks)"
		efault "$f" $((cs + cs / 2)) $((cs / 2)) ||
			fail "$tag: write from a bad buffer did not fail"
		[ "$(stat -c %s "$f")" = 0 ] ||
			fail "$tag: size $(stat -c %s "$f") after the failed write" ;;
	esac
	check_leak "$tag"
	umount "$M"
	run_ntfsck $IMG "$case-c$cs"
}

# the EOF split needs clusters smaller than a page, but larger than a block
for cs in 1024 2048; do
	run_case eofsplit "$cs"
	run_case eofshort "$cs"
done
for cs in $CLUSTERS; do
	run_case rollback "$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
