# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): when the rollback of a failed
# buffered write cannot zero what the write did not reach, the delalloc
# clusters whose folios the rollback then drops must not stay reserved.
#
# ntfs_write_rollback() zeroes [pos, end) from the old initialized size on.
# When that zeroing fails, it moves the initialized size back and drops the
# page cache from there, including the dirty folio of the edge cluster that
# ->iomap_begin() zeroed at the end of the write.  Only an extending write
# then punches out delalloc clusters, and only past the old end of file, so
# the cluster at the end of a write inside the file stays reserved with no
# folio, and writeback never allocates it.
# For each of $CLUSTERS and both cases of delalloc_rollback_zero_failure.py
# ("inside": a write of [2.5, 6.5) clusters into a file of 16 clusters of
# holes; "extending": the same into a file of 4 clusters), the helper steps
# /proc/thread-self/fail-nth over the write until the injected failure is
# in the rollback's iomap_zero_range(); then f_bfree after sync must equal
# a fresh mount's count ("leak N" on failure, N in clusters).  It goes on
# from the next fault site until the write has none left.  At least one
# attempt per case must reach the rollback zeroing.  Then ntfsck -n.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 2 > /sys/kernel/debug/$f/verbose	# 2: with the stack trace
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
# page cache folios are GFP_HIGHUSER_MOVABLE, which fail_page_alloc skips
# by default
echo N > /sys/kernel/debug/fail_page_alloc/ignore-gfp-highmem
IMG=/mnt/rollback-zero.img
bfree() { sync; stat -f -c %f "$M"; }
remount_free() {	# fresh count from $Bitmap; the umount evicts the inode
	umount "$M" || return 1
	mount -i -t ntfs -o loop $IMG "$M" || return 1
	stat -f -c %f "$M"
}
for cs in $CLUSTERS; do
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "rollback zero c$cs mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "rollback zero c$cs mount"; continue; }
	for case in inside extending; do
		tag="rollback zero failure $case c$cs"
		mark "$tag"
		first=1 hits=0 bad=0
		while :; do
			out=$(python3 "$HARNESS/delalloc_rollback_zero_failure.py" \
				"$M/f-$case" "$cs" "$case" "$first")
			rc=$?
			printf '%s\n' "$out"
			[ $rc = 0 ] || break
			n=${out##*hit }
			hits=$((hits + 1))
			a=$(bfree); b=$(remount_free) || { fail "$tag remount"; bad=1; break; }
			if [ "$a" = "$b" ]; then
				echo "fail-nth $n: no leak (free $a)"
			else
				echo "FAIL: $tag: fail-nth $n: leak $((b - a)) clusters (statfs after sync $a, after remount $b)"
				bad=1
			fi
			first=$((n + 1))
		done
		if [ "$rc" = 2 ] || [ "$rc" -gt 3 ]; then
			fail "$tag: helper error rc=$rc"
		elif [ $hits = 0 ]; then
			fail "$tag: no injected failure reached the rollback's iomap_zero_range()"
		elif [ $bad = 0 ]; then
			echo "PASS: $tag ($hits attempts in the rollback zeroing)"
		fi
	done
	umount "$M"
	run_ntfsck $IMG "rollback-zero-c$cs"
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
