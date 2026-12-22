# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): FALLOC_FL_INSERT_RANGE of almost
# LLONG_MAX bytes behind a delalloc cluster that is dirty only in part.
#
# The driver remembers up to where such clusters can lie, and writeback zeroes
# the ones it allocates below that. A shrink left that limit past the end of the
# file, and the insert added its length to it, which overflowed. Writeback then
# wrote the dirty sector only, and the rest of the cluster showed what was on the
# disk before. The image is filled with 0xee first. For each of $CLUSTERS from
# 4096 on.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/insover.img
cat > /mnt/insover.py <<'PY'
import ctypes, mmap, os, sys
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong]
f, cs = sys.argv[1], int(sys.argv[2])
fd = os.open(f, os.O_RDWR | os.O_CREAT, 0o644)
os.ftruncate(fd, 8 * cs)
m = mmap.mmap(fd, 8 * cs)
# mmap() zeroes the part of the file it maps, so let the file grow after it
os.ftruncate(fd, 0)
os.ftruncate(fd, 8 * cs)
os.pwrite(fd, b"a" * 512, 0)
m[cs] = 1
os.pwrite(fd, b"b" * 512, 4 * cs)
m[7 * cs] = 1
m.close()
os.ftruncate(fd, 2 * cs)
if libc.fallocate(fd, 0x20, cs, (1 << 63) - 4 * cs):    # FALLOC_FL_INSERT_RANGE
    sys.exit("SKIP insert: " + os.strerror(ctypes.get_errno()))
os.fsync(fd)
os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
got = os.pread(fd, cs, 0)
bad = cs - 512 - got[512:].count(0)
if got[:512] != b"a" * 512:
    print("the data is wrong")
print(f"{bad} old bytes in the first cluster")
sys.exit(bad > 0 or got[:512] != b"a" * 512)
PY
for cs in $CLUSTERS; do
	[ "$cs" -ge 4096 ] || continue
	tag="insert range overflow c$cs"
	mark "$tag"
	rm -f $IMG; head -c 64M /dev/zero | tr '\0' '\356' > $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount_drv ntfs $IMG || { fail "$tag mount"; continue; }
	if python3 /mnt/insover.py "$M/f" "$cs"; then echo "PASS: $tag"; else fail "$tag"; fi
	rm -f "$M/f"
	umount "$M"
done
rm -f $IMG
dmesg_check
echo "### done"
