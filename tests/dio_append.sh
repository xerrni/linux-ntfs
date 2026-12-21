# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): direct appends must not show
# old disk contents to readers, and must leave the right data and size.
#
# A direct write past the end of the file allocates its clusters before the
# data is on them. For each of $CLUSTERS: fill the free space with 0x5a and
# free it, then run dio_append.py, whose header says what it does, for $SECS
# (default 5) seconds. ntfsck must find nothing.
#
# Example:
#   CLUSTERS="512 4096 65536" tests/run_guest_script.sh BUILD WORK tests/dio_append.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1200m tmpfs /mnt
IMG=/mnt/dio-append.img
for cs in $CLUSTERS; do
	tag="dio append c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 600M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	# 1 MiB at a time, then the clusters that are left
	for bs in 1M "$cs"; do
		tr '\0' '\132' < /dev/zero 2>/dev/null |
			dd of="$M/fill$bs" bs="$bs" iflag=fullblock 2>/dev/null
		sync
	done
	rm "$M"/fill*; sync
	if python3 "$HARNESS/dio_append.py" "$M" "$cs" "${SECS:-5}"; then echo "PASS: $tag"
	else fail "$tag"; fi
	umount "$M"
	run_ntfsck $IMG "dio-append-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
