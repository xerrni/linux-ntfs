# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a writeback that cannot allocate
# clusters must not lose the data of a write that runs at the same time.
#
# A failed allocation turns the delalloc clusters of the folio back into holes.
# A buffered write that mapped them before and waits for the folio must map them
# again: if it copied into the page cache, the dirty data would sit over a hole,
# which writeback skips without an error.
# For each of $CLUSTERS, for $SECS seconds on a sparse file: two writers put
# numbered records into random blocks of the same folios and fsync() on their
# own file descriptor, while a third process writes there, too, and calls
# fsync() with /proc/thread-self/fail-nth set, so that allocations fail.  An
# fsync() that returns 0 says that no write since the previous one on that
# descriptor was lost, so those records have to be on the disk after a remount.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
#
# Example:
#   CLUSTERS="512 4096 65536" tests/run_guest_script.sh BUILD WORK tests/delalloc_error_write_race.sh
#
# A lost record can also come from fs/iomap: iomap_writeback_folio() recorded a
# failed writeback only after it had ended it, and an fsync() in between
# succeeded.  That is rare without a delay there (seen once in about 70 volumes).
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$f/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
IMG=/mnt/errrace.img
for cs in $CLUSTERS; do
	tag="error write race c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	timeout 60 python3 "$HARNESS"/delalloc_error_write_race.py write "$M" "$W/acked-$cs" "${SECS:-8}" ||
		fail "$tag writers"
	umount "$M"
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag remount"; continue; }
	if python3 "$HARNESS"/delalloc_error_write_race.py check "$M" "$W/acked-$cs"; then
		echo "PASS: $tag"
	else
		fail "$tag: records are lost after a successful fsync()"
	fi
	umount "$M"
	run_ntfsck $IMG "errrace-c$cs"
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION|Failed to allocate clusters" dmesg_check
echo "### done"
