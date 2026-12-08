# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a shrinking truncate that
# fails part way must leave the file loadable.
#
# ntfs_non_resident_attr_shrink() freed the clusters past the new size and
# wrote the smaller allocated size first, then took a new search context
# to write the data size.  When that failed, the record kept the old data
# size above the new allocated size, and after a remount the inode failed
# to load as corrupt (EIO).  The rollback of a failed write reaches the
# same code (delalloc_rollback_failure).
# For each of $CLUSTERS, truncate_shrink_failure.py steps
# /proc/thread-self/fail-nth over an ftruncate() of 8 clusters of data to
# 2.5 clusters until an injected failure is in the shrink.  After each
# such failure and a remount, the file must open, keep the old or the new
# size and hold its data below the new size.  It goes on from the next
# fault site until the truncate has none left, and stops at the first file
# that does not load.  At least one attempt must reach the shrink.  Then
# ntfsck -n.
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
echo N > /sys/kernel/debug/fail_page_alloc/ignore-gfp-highmem

IMG=/mnt/shrink-fail.img
helper="$HARNESS/truncate_shrink_failure.py"
judged=0
for cs in $CLUSTERS; do
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "shrink failure c$cs mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "shrink failure c$cs mount"; continue; }
	tag="shrink failure c$cs"
	mark "$tag"
	first=1 hits=0 bad=0
	while :; do
		out=$(python3 "$helper" "$M/f" "$cs" run "$first")
		rc=$?
		printf '%s\n' "$out"
		[ $rc = 0 ] || break
		read -r _ n res <<< "${out##*$'\n'}"
		if ! { umount "$M" && mount -i -t ntfs -o loop $IMG "$M"; }; then
			fail "$tag remount"; bad=1; break
		fi
		if chk=$(python3 "$helper" "$M/f" "$cs" check); then
			echo "fail-nth $n ($res): $chk"
		else
			echo "FAIL: $tag: fail-nth $n ($res): $chk"
			# a file that does not load cannot be reset or removed
			bad=1; break
		fi
		hits=$((hits + 1))
		first=$((n + 1))
	done
	judged=$((judged + hits))
	if [ "$rc" = 2 ] || [ "$rc" -gt 3 ]; then
		fail "$tag: helper error rc=$rc"
	elif [ $bad = 0 ]; then
		echo "PASS: $tag ($hits failures in the shrink)"
	fi
	umount "$M"
	run_ntfsck $IMG "shrink-fail-c$cs"
done
[ $judged -gt 0 ] || fail "shrink failure: no injected failure reached the shrink"
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION|Failed to get search context" dmesg_check
echo "### done"
