# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): when the rollback of a failed
# buffered write itself fails part way, the delalloc clusters whose folios
# it drops must not stay reserved.
#
# ntfs_write_rollback() moves the initialized size back and drops the page
# cache from there, including the dirty folio of an edge cluster that
# ->iomap_begin() zeroed.  Only its data size update punches out delalloc
# clusters, and only past the old end of file.  So when the zeroing before
# the drop fails (a write inside the file), or when setting the
# initialized size fails and the data size update is skipped (a write past
# the end of file), such a cluster stays reserved with no folio, and
# writeback never allocates it.
# For each of $CLUSTERS and both cases of delalloc_rollback_failure.py
# ("inside": a write of [2.5, 6.5) clusters into a file of 16 clusters of
# holes; "past_eof": a write of [5.5, 7.5) clusters into a file of 4
# clusters of data), the helper steps /proc/thread-self/fail-nth over the
# write until an injected failure is in the rollback; then f_bfree after
# sync must equal a fresh mount's count ("leak N" on failure, N in
# clusters).  It goes on from the next fault site until the write has none
# left.  Failures in the rollback other than its zeroing and its
# initialized size update are reported, not judged.  At least one attempt
# over all cases must reach the rollback.  Then ntfsck -n.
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
IMG=/mnt/rollback-fail.img
bfree() { sync; stat -f -c %f "$M"; }
remount_free() {	# fresh count from $Bitmap; the umount evicts the inode
	umount "$M" || return 1
	mount -i -t ntfs -o loop $IMG "$M" || return 1
	stat -f -c %f "$M"
}
judged=0
for cs in $CLUSTERS; do
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "rollback failure c$cs mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "rollback failure c$cs mount"; continue; }
	for case in inside past_eof; do
		tag="rollback failure $case c$cs"
		mark "$tag"
		first=1 hits=0 bad=0
		while :; do
			out=$(python3 "$HARNESS/delalloc_rollback_failure.py" \
				"$M/f-$case" "$cs" "$case" "$first")
			rc=$?
			printf '%s\n' "$out"
			[ $rc = 0 ] || break
			read -r _ n k <<< "${out##*$'\n'}"
			a=$(bfree); b=$(remount_free) || { fail "$tag remount"; bad=1; break; }
			if [ "$a" = "$b" ]; then
				echo "fail-nth $n ($k): no leak (free $a)"
			elif [ "$k" = other ]; then
				echo "fail-nth $n ($k, not judged): leak $((b - a)) clusters (statfs after sync $a, after remount $b)"
			else
				echo "FAIL: $tag: fail-nth $n ($k): leak $((b - a)) clusters (statfs after sync $a, after remount $b)"
				bad=1
			fi
			[ "$k" = other ] || hits=$((hits + 1))
			first=$((n + 1))
		done
		judged=$((judged + hits))
		if [ "$rc" = 2 ] || [ "$rc" -gt 3 ]; then
			fail "$tag: helper error rc=$rc"
		elif [ $bad = 0 ]; then
			echo "PASS: $tag ($hits failures in the rollback's zeroing or initialized size update)"
		fi
	done
	umount "$M"
	run_ntfsck $IMG "rollback-fail-c$cs"
done
[ $judged -gt 0 ] || fail "rollback failure: no injected failure reached the rollback's zeroing or initialized size update"
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION|Failed to roll back the size update" dmesg_check
echo "### done"
