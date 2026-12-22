# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): writes to a compressed file that
# stop early.
#
# 1. short copy: the source of a write that covers a whole compression block
#    becomes unreadable while it is copied. ntfs_compress_write() had not read
#    the pages of the block, and wrote what they held to disk
#    (compressed_short_copy, C, built by make -C tests; $SECS seconds, default 8).
# 2. short count: a 1 MiB write to a volume with less space than that returns
#    what it wrote, which reads back right, and the next write gets ENOSPC.
#    It returned only ENOSPC, and the rollback removed the written blocks.
# Then ntfsck -n and a dmesg check.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/compshort.img
BIN=$HARNESS/compressed_short_copy
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
compress() {	# make an empty compressed file
	: > "$1" && setfattr -n system.ntfs_attrib_be -v 0x00000800 "$1"
}
for cs in ${COMP_CLUSTERS:-4096}; do
	tag="compressed short copy c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	block=$((16 * cs))
	compress "$M/f" || fail "$tag setfattr"
	# not with ">": a compressed file cannot be truncated
	head -c $block /dev/zero | tr '\0' O | dd of="$M/f" bs=$block iflag=fullblock conv=notrunc status=none
	if timeout 60 "$BIN" "$M/f" $block "${SECS:-8}" "$(findmnt -no SOURCE "$M")"; then
		echo "PASS: $tag"
	else
		fail "$tag"
	fi
	tag="compressed short count c$cs"
	compress "$M/g" || fail "$tag setfattr"
	if python3 - "$M" $block <<'PY'
import errno, os, sys
m, block = sys.argv[1], int(sys.argv[2])
fd = os.open(f"{m}/fill", os.O_WRONLY | os.O_CREAT)
# Leave room for a few compression blocks, not for 1 MiB.
left = os.statvfs(m).f_bavail * os.statvfs(m).f_frsize - 8 * block
while left > 0:
    left -= os.write(fd, bytes(min(left, 1 << 20)))
os.fsync(fd)
os.close(fd)
data = os.urandom(1 << 20)
fd = os.open(f"{m}/g", os.O_RDWR)
try:
    n = os.write(fd, data)
    what = ""
except OSError as e:
    n, what = 0, f", {errno.errorcode[e.errno]}"
free = os.statvfs(m).f_bavail * os.statvfs(m).f_frsize
print(f"wrote {n} of {len(data)} bytes{what}, {free} bytes free")
bad = not 0 < n < len(data) or os.fstat(fd).st_size != n
try:
    # Not all of a block may fit in what is left.
    more = os.write(fd, data[n:])
    print(f"the next write wrote {more} more bytes")
    bad = True
except OSError as e:
    bad |= e.errno != errno.ENOSPC
os.fsync(fd)
with open("/proc/sys/vm/drop_caches", "w") as f:
    f.write("3")
bad |= os.pread(fd, len(data), 0) != data[:n]
sys.exit(bad)
PY
	then
		echo "PASS: $tag"
	else
		fail "$tag"
	fi
	umount "$M"
	run_ntfsck $IMG "compshort-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
