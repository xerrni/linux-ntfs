# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a small file must be able to grow
# while its page is being dropped from the page cache.
#
# A file that no longer fits in the MFT record becomes non-resident. That is
# done with the mrec_lock held, so it only tries the lock of folio 0, and when
# somebody had that, ntfs_resident_attr_resize() returned -EBUSY, or -ENOMEM
# when the folio was gone a moment later, to the caller of the system call.
# For each of $CLUSTERS and each way to grow a file, for $SECS (default 3)
# seconds: truncate it to 0, write a few bytes and make it 2048 bytes long, while
# two processes call posix_fadvise(POSIX_FADV_DONTNEED) and read it, and two
# others fault its page in through a mapping. Nothing may fail. Writeback of the file does not hold the folio: neither fdatasync()
# nor sync_file_range() made a write fail.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/resident_grow_reader.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/resgrow.img
for cs in $CLUSTERS; do
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "resident grow c$cs mkntfs"; continue; }
	mount -i -t ntfs -o loop,streams_interface=windows $IMG "$M" || { fail "resident grow c$cs mount"; continue; }
	for op in write direct truncate falloc stream strunc; do
		tag="resident grow $op c$cs"
		mark "$tag"
		if timeout 60 python3 "$HARNESS/resident_grow_reader.py" "$M" "${SECS:-3}" $op; then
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
