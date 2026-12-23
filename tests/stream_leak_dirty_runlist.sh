# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): deleting a file right after
# writeback has allocated clusters for its data frees its named streams too.
#
# Writeback marks the runlist of the file dirty, and the mapping pairs follow
# when the inode is written. A file deleted in between was freed from the
# runlist, and every $DATA attribute was skipped, also the named ones, whose
# clusters then stayed allocated.
#
# For each of $CLUSTERS: write 4 MiB to f:s and sync, write 1 MiB to f and
# start its writeback with sync_file_range(), delete f. The free space must be
# what it was before, and ntfsck -n must find nothing. "stream" starts the
# writeback of f:s instead and deletes f before f:s is written. "truncate"
# truncates f to 0 after the writeback and syncs before it deletes f.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/stream-leak.img
cat > /mnt/stream_leak.py <<'PY'
import ctypes, os, sys
mnt, how = sys.argv[1], sys.argv[2]
libc = ctypes.CDLL(None, use_errno=True)
libc.sync_file_range.argtypes = [ctypes.c_int, ctypes.c_long, ctypes.c_long, ctypes.c_uint]
f = os.path.join(mnt, "f")

def free():
    os.sync()
    v = os.statvfs(mnt)
    return v.f_bfree * v.f_frsize

def start_writeback(fd, size):
    """Allocate the clusters, but leave the mapping pairs for later."""
    if libc.sync_file_range(fd, 0, size, 7):
        sys.exit("sync_file_range: " + os.strerror(ctypes.get_errno()))

def once(stream):
    fd = os.open(f, os.O_RDWR | os.O_CREAT)
    if stream:
        s = os.open(f + ":s", os.O_RDWR | os.O_CREAT)
        os.write(s, b"s" * (4 << 20))
        if how == "stream":
            start_writeback(s, 4 << 20)
        else:
            os.fsync(s)
        os.close(s)
        if how == "stream":
            os.close(fd)
            os.unlink(f)
            return
    os.sync()
    os.write(fd, b"d" * (1 << 20))
    if how == "control":
        os.fsync(fd)
    else:
        start_writeback(fd, 1 << 20)
    if how == "truncate":
        # the data is resident then, and nothing cleared the dirty flag
        os.ftruncate(fd, 0)
        os.fsync(fd)
        os.sync()
    os.close(fd)
    os.unlink(f)

once(False)             # let the MFT and the directory grow first
before = free()
once(True)
lost = before - free()
print(f"{lost} bytes of free space lost")
sys.exit(lost != 0)
PY
for cs in $CLUSTERS; do
for how in control writeback truncate stream; do
	tag="stream leak, $how c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop,streams_interface=windows $IMG "$M" ||
		{ fail "$tag mount"; continue; }
	if python3 /mnt/stream_leak.py "$M" $how; then
		echo "PASS: $tag"
	else
		fail "$tag"
	fi
	umount "$M"
	run_ntfsck $IMG "stream-leak-$how-c$cs"
done
done
rm -f $IMG
dmesg_check
echo "### done"
