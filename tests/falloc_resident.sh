# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): fallocate() of a small file whose
# clusters were allocated by writeback and dropped by a truncate to 0, before
# the inode was written. The file is resident then and has no mapping pairs to
# update, so the call must work and give the file its size. For the file and
# for a named stream; then ntfsck -n and a dmesg check.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/falloc_resident.sh
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/falloc-resident.img
for cs in $CLUSTERS; do
	tag="falloc resident c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop,streams_interface=windows $IMG "$M" || { fail "$tag mount"; continue; }
	python3 - "$M" <<'PY'
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong]
libc.sync_file_range.argtypes = [ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong, ctypes.c_uint]
bad = 0
open(f"{sys.argv[1]}/f", "w").close()
for name in "f", "f:s":
    fd = os.open(f"{sys.argv[1]}/{name}", os.O_RDWR | os.O_CREAT)
    os.pwrite(fd, b"x" * 65536, 0)
    if libc.sync_file_range(fd, 0, 0, 7):   # allocates, does not write the inode
        sys.exit(f"sync_file_range: {os.strerror(ctypes.get_errno())}")
    os.ftruncate(fd, 0)
    r = libc.fallocate(fd, 0, 0, 100)
    e = ctypes.get_errno()
    size = os.fstat(fd).st_size
    print(f"{name}: fallocate {os.strerror(e) if r else 'worked'}, size {size}")
    bad |= r != 0 or size != 100
    os.close(fd)
sys.exit(bad)
PY
	rc=$?
	if [ $rc = 0 ]; then echo "PASS: $tag"; else fail "$tag"; fi
	umount "$M"
	run_ntfsck $IMG "falloc-resident-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
