# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a store through a shared
# mapping into a page past the initialized size must not make old disk
# contents readable between the old initialized size and that page (see
# mkwrite_past_init.py).  For each of $CLUSTERS: a fresh 64 MiB volume with
# its free space filled with a marker, the cases checked in the page cache,
# a remount, the same check on disk, ntfsck -n; a dmesg check at the end.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/mkwrite-past-init.img
for cs in $CLUSTERS; do
	tag="mkwrite past init c$cs"
	mark "$tag"
	rm -f "$IMG"; truncate -s 64M "$IMG"
	mkntfs -F -Q -q -c "$cs" "$IMG" >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop "$IMG" "$M" || { fail "$tag mount"; continue; }
	python3 "$HARNESS/mkwrite_past_init.py" "$M" "$cs" run
	rc=$?; [ $rc -le 1 ] || fail "$tag run: helper error rc=$rc"
	umount "$M"
	mount -i -t ntfs -o loop "$IMG" "$M" || { fail "$tag remount"; continue; }
	python3 "$HARNESS/mkwrite_past_init.py" "$M" "$cs" check
	rc=$?; [ $rc -le 1 ] || fail "$tag check: helper error rc=$rc"
	umount "$M"
	run_ntfsck "$IMG" "mkwrite-past-init-c$cs"
done
rm -f "$IMG"
dmesg_check
echo "### done"
