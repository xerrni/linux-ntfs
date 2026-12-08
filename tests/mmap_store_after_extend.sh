# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a store through a shared
# mapping into the page that held the end of file, made after a write grew
# the file, must reach the disk (see mmap_store_after_extend.py). For each of
# $CLUSTERS: a fresh 64 MiB volume, the cases checked with read(2) right
# away, a remount, the same check on disk, ntfsck -n. Then ext4 with 1 KiB
# blocks as a control, and a dmesg check at the end.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/mmap-store-after-extend.img
one() {	# one TAG FSTYPE: run the helper, remount, check again
	local tag=$1 fs=$2 rc
	python3 "$HARNESS/mmap_store_after_extend.py" "$M" "$tag" run
	rc=$?; [ $rc -le 1 ] || fail "mmap store after extend $tag run: helper error rc=$rc"
	umount "$M"
	mount -i -t "$fs" -o loop "$IMG" "$M" || { fail "mmap store after extend $tag remount"; return 1; }
	python3 "$HARNESS/mmap_store_after_extend.py" "$M" "$tag" check
	rc=$?; [ $rc -le 1 ] || fail "mmap store after extend $tag check: helper error rc=$rc"
	umount "$M"
}
for cs in $CLUSTERS; do
	tag="ntfs c$cs"
	mark "mmap store after extend $tag"
	rm -f "$IMG"; truncate -s 64M "$IMG"
	mkntfs -F -Q -q -c "$cs" "$IMG" >/dev/null 2>&1 || { fail "mmap store after extend $tag mkntfs"; continue; }
	mount -i -t ntfs -o loop "$IMG" "$M" || { fail "mmap store after extend $tag mount"; continue; }
	one "$tag" ntfs && run_ntfsck "$IMG" "mmap-store-after-extend-c$cs"
done
tag="ext4 b1024"
mark "mmap store after extend $tag"
rm -f "$IMG"; truncate -s 64M "$IMG"
if ! mkfs.ext4 -q -F -b 1024 "$IMG" >/dev/null 2>&1; then
	fail "mmap store after extend $tag mkfs.ext4"
elif ! mount -i -t ext4 -o loop "$IMG" "$M"; then
	fail "mmap store after extend $tag mount"
else
	one "$tag" ext4
fi
rm -f "$IMG"
dmesg_check
echo "### done"
