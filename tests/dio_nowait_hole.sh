# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a RWF_NOWAIT direct write
# over an allocated range and a hole must not fail with EAGAIN after it has
# written the allocated part (see dio_nowait_hole.py). For each of
# $CLUSTERS: a fresh 64 MiB volume, the case, ntfsck -n. Then ext4 with
# 1 KiB blocks for reference (it fails the same way, so it does not count),
# and a dmesg check at the end.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/dio-nowait-hole.img
one() {	# one TAG [--info]: run the helper on the volume mounted at $M
	local rc
	python3 "$HARNESS/dio_nowait_hole.py" "$M" "$@"
	rc=$?; [ $rc -le 1 ] || fail "dio nowait hole $1: helper error rc=$rc"
	umount "$M"
}
for cs in $CLUSTERS; do
	tag="ntfs c$cs"
	mark "dio nowait hole $tag"
	rm -f "$IMG"; truncate -s 64M "$IMG"
	mkntfs -F -Q -q -c "$cs" "$IMG" >/dev/null 2>&1 || { fail "dio nowait hole $tag mkntfs"; continue; }
	mount -i -t ntfs -o loop "$IMG" "$M" || { fail "dio nowait hole $tag mount"; continue; }
	one "$tag" && run_ntfsck "$IMG" "dio-nowait-hole-c$cs"
done
tag="ext4 b1024"
mark "dio nowait hole $tag"
rm -f "$IMG"; truncate -s 64M "$IMG"
if ! mkfs.ext4 -q -F -b 1024 "$IMG" >/dev/null 2>&1; then
	fail "dio nowait hole $tag mkfs.ext4"
elif ! mount -i -t ext4 -o loop "$IMG" "$M"; then
	fail "dio nowait hole $tag mount"
else
	one "$tag" --info
fi
rm -f "$IMG"
dmesg_check
echo "### done"
