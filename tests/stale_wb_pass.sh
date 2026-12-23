# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): one writeback pass over a large
# file must not write what was punched and written again meanwhile through the
# mapping it made before (see stale_wb_pass.py). One fresh volume per cluster
# size of $CLUSTERS, RACE_SECONDS (default 20) each, on a loop device with a
# short queue, so that the pass takes longer. Then ntfsck -n and a dmesg check.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/wb-pass.img
for cs in $CLUSTERS; do
	tag="wb pass c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	dev=$(losetup -f --show $IMG)
	echo 4 > "/sys/block/${dev#/dev/}/queue/nr_requests"
	echo 64 > "/sys/block/${dev#/dev/}/queue/max_sectors_kb"
	mount -i -t ntfs "$dev" "$M" || { fail "$tag mount"; losetup -d "$dev"; continue; }
	if python3 "$HARNESS"/stale_wb_pass.py "$M"/f "${RACE_SECONDS:-20}"; then
		echo "PASS: $tag"
	else
		fail "$tag: data lost"
	fi
	umount "$M"
	losetup -d "$dev"
	run_ntfsck $IMG "wb-pass-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
