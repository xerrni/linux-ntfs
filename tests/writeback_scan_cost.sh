# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): how long fsync() takes to
# write back a new file into free space that is cut into one-cluster
# pieces. Each writeback mapping then gets one cluster, and the writeback
# looks up the dirty marks of the folios after it, up to 16 MiB ahead, for
# every mapping. Run it on two kernels, one without that lookup, to see what
# the lookup costs.
#
# On a 160 MiB volume with 4 KiB clusters in tmpfs, two ways to cut the free
# space: interleave writes two files in alternating 4 KiB O_DIRECT blocks
# until the volume is full and deletes one (direct writes allocate ahead,
# so the pieces come out larger); punch fills the volume with one file and
# punches out every other 4 KiB cluster of it. Then write a file of three
# quarters of the freed space with 1 MiB pwrite()s and time fsync(). Each run
# is a PASS line with the time and the extent count, or a FAIL when a step
# itself failed. Run it on the fast kernel flavour. RUNS=3 by default.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/wb-scan.img
RUNS=${RUNS:-3}
sysctl -q -w vm.dirty_bytes=2147483648 vm.dirty_background_bytes=2147483648 \
	vm.dirty_expire_centisecs=360000 vm.dirty_writeback_centisecs=0
ms() { echo $(($(date +%s%N) / 1000000)); }

for mode in interleave punch; do
for run in $(seq 1 "$RUNS"); do
	tag="$mode run$run"
	mark "$tag"
	rm -f $IMG; truncate -s 160M $IMG
	if ! mkntfs -F -Q -q -c 4096 $IMG >/dev/null 2>&1 ||
	   ! mount -i -t ntfs -o loop $IMG "$M"; then
		fail "$tag mkntfs/mount"; continue
	fi
	if ! freed=$(python3 - "$M" "$mode" <<'PY'
import ctypes, errno, mmap, os, sys
mnt, mode = sys.argv[1], sys.argv[2]
buf = mmap.mmap(-1, 1 << 20)
buf.write(b"\x5a" * (1 << 20))
step = 4096 if mode == "interleave" else 1 << 20
a = os.open(f"{mnt}/keep", os.O_RDWR | os.O_CREAT | os.O_DIRECT, 0o644)
b = os.open(f"{mnt}/gone", os.O_RDWR | os.O_CREAT | os.O_DIRECT, 0o644) \
    if mode == "interleave" else -1
i = 0
try:
    while True:
        os.pwrite(a, memoryview(buf)[:step], i * step)
        if b >= 0:
            os.pwrite(b, memoryview(buf)[:step], i * step)
        i += 1
except OSError as e:
    if e.errno != errno.ENOSPC:
        raise
size = i * step
if b >= 0:
    os.close(b)
    os.unlink(f"{mnt}/gone")
else:
    libc = ctypes.CDLL(None, use_errno=True)
    libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long,
                               ctypes.c_long]
    for off in range(0, size, 8192):
        # FALLOC_FL_KEEP_SIZE | FALLOC_FL_PUNCH_HOLE
        if libc.fallocate(a, 3, off, 4096):
            sys.exit(f"punch at {off}: {os.strerror(ctypes.get_errno())}")
os.close(a)
print((size if b >= 0 else size // 2) >> 20)
PY
	)
	then
		fail "$tag fill"; umount "$M"; continue
	fi
	sync
	size=$((freed * 3 / 4))
	xfs_io -f -c "pwrite -q -b 1m 0 ${size}m" "$M/f" ||
		{ fail "$tag write"; umount "$M"; continue; }
	t0=$(ms)
	xfs_io -c fsync "$M/f" || fail "$tag fsync"
	t1=$(ms)
	ext=$(xfs_io -c "fiemap" "$M/f" 2>/dev/null | grep -c -v -E ':$|hole')
	echo "PASS: $tag: $size MiB, fsync $((t1 - t0)) ms, $ext extents"
	umount "$M"
	run_ntfsck $IMG "$mode-$run"
done
done
rm -f $IMG
dmesg_check
echo "### done"
