# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): st_blocks of a file must not
# change when another attribute of its inode grows.
#
# ntfs set i_blocks of the file from the allocation of whatever attribute it
# had just resized, so after setxattr() with a value too large for the MFT
# record, stat() reported the size of the $EA attribute until the inode was
# read again.
# For each of $CLUSTERS: a 1 MiB file, a 60000-byte user.* attribute, and
# st_blocks before it, after it and after a remount must be equal.  Then
# ntfsck -n.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/attr_st_blocks.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/attrblocks.img
for cs in $CLUSTERS; do
	tag="attr st_blocks c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	xfs_io -f -c "pwrite -q 0 1m" -c fsync "$M"/f
	b1=$(stat -c %b "$M"/f)
	python3 -c "import os, sys; os.setxattr(sys.argv[1], 'user.big', b'x' * 60000)" "$M"/f ||
		fail "$tag setxattr"
	sync
	b2=$(stat -c %b "$M"/f)
	umount "$M"; mount -i -t ntfs -o loop $IMG "$M"
	b3=$(stat -c %b "$M"/f)
	n=$(python3 -c "import os, sys; print(len(os.getxattr(sys.argv[1], 'user.big')))" "$M"/f)
	umount "$M"
	echo "$tag: st_blocks $b1, $b2 after setxattr, $b3 after remount; xattr of $n bytes"
	if [ "$b1" = "$b2" ] && [ "$b1" = "$b3" ] && [ "$n" = 60000 ]; then
		echo "PASS: $tag"
	else
		fail "$tag"
	fi
	run_ntfsck $IMG "attrblocks-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
