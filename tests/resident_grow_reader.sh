# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a write to a small file must not
# fail because somebody reads the file, or because its last data is being
# written back.
#
# A write that no longer fits in the MFT record makes the data non-resident.
# It holds the mrec_lock then, so it only tries the lock of folio 0, and when
# somebody has that, ntfs_resident_attr_resize() returned -EBUSY to the caller
# of write(). For each of $CLUSTERS, buffered and direct, for $SECS (default 3)
# seconds: truncate a file to 0, write 512 bytes and then 1536 more, while three
# processes drop it from the page cache and read it, or start writeback of
# it with sync_file_range(). Every write has to succeed.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/resident_grow_reader.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/resgrow.img
for cs in $CLUSTERS; do
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "resident grow c$cs mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "resident grow c$cs mount"; continue; }
	for how in "buffered read" "buffered flush" "direct read" "direct flush"; do
		tag="resident grow $how c$cs"
		mark "$tag"
		# shellcheck disable=SC2086 # two arguments
		if timeout 60 python3 "$HARNESS/resident_grow_reader.py" "$M/f-${how% *}" "${SECS:-3}" $how; then
			echo "PASS: $tag"
		else
			fail "$tag"
		fi
	done
	umount "$M"
	run_ntfsck $IMG "resgrow-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
