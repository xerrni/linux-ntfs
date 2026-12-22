# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a buffered write that raises
# initialized_size over a delalloc cluster of which only the first block is
# dirty must not let a page fault read the old data of that cluster while
# its copy is blocked (userfaultfd), after writeback allocated the cluster.
# The free space is filled with 0xee first. Fails on ntfs-next and on v6 of
# the delalloc series with clusters of 1 to 4 KiB: __ntfs_extend_initialized_size()
# zeroes nothing when the write starts at or below the old initialized size.
# With clusters larger than a page, also append to a cluster whose first page
# was written and synced: the cluster is allocated, and its other pages must not
# show old data either.  With "hole before", the write starts in a hole and the
# cluster is a later part of it.  With "direct", that write uses O_DIRECT, meets
# the hole, and goes on through the page cache.
# For each of $CLUSTERS, 1024 and 2048: init_extend_stale (C, built by make -C tests),
# then ntfsck -n. 512-byte clusters have no clean block to expose.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/initext.img
BIN=$HARNESS/init_extend_stale
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
# 1 and 2 KiB clusters are not in the default $CLUSTERS but show the bug too
# shellcheck disable=SC2086 # $CLUSTERS is a list of sizes, split on purpose
for cs in $(printf '%s\n' $CLUSTERS 1024 2048 | sort -nu); do
	tag="init extend stale c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "mkntfs c$cs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "mount c$cs"; continue; }
	# old data in every free cluster: fill the volume, then delete the file
	xfs_io -f -c "pwrite -q -S 0xee -b 1m 0 64m" "$M/fill" 2>/dev/null
	sync; rm -f "$M/fill"; sync
	unit=$((cs > 4096 ? cs : 4096))
	if "$BIN" "$M/f" $((4 * unit)) "$cs"; then echo "PASS: $tag"; else fail "$tag"; fi
	if "$BIN" "$M/h" $((4 * unit)) "$cs" 0 $unit; then echo "PASS: $tag hole before"; else fail "$tag hole before"; fi
	if "$BIN" "$M/d" $((4 * unit)) "$cs" 512 $unit 1; then echo "PASS: $tag direct"; else fail "$tag direct"; fi
	if [ "$cs" -gt 4096 ]; then
		if "$BIN" "$M/g" $((4 * unit)) "$cs" 4096; then echo "PASS: $tag synced"; else fail "$tag synced"; fi
	fi
	umount "$M"
	run_ntfsck $IMG "initext-c$cs"
done
dmesg_check
echo "### done"
