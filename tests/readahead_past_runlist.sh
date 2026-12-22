# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): readahead(2) racing a shrink
# of the file must not map past the end of the runlist.  do_page_cache_ra()
# reads i_size before the invalidate lock, so it can ask for offsets the
# shrink has already cut off; ntfs_read_iomap_begin_non_resident() returned
# a negative length for them ("WARNING in iomap_iter", syzbot ci on "ntfs:
# trim the sizes after a short write" v11).  For each of $CLUSTERS and each
# mode of readahead_past_runlist (C, built by make -C tests) in $RA_MODES
# (default "shortwrite truncate": the short write rollback, then ftruncate
# up and down), each $RA_SECONDS (default 20), then ntfsck -n.  The
# warning is a WARN_ON_ONCE: only the first case that hits it fails.
# shardable
. "$HARNESS/guest_lib.sh"
BIN=$HARNESS/readahead_past_runlist
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/ra.img
for cs in $CLUSTERS; do
	for mode in ${RA_MODES:-shortwrite truncate}; do
		tag="readahead past runlist $mode c$cs"
		my_turn || continue
		mark "$tag"
		rm -f $IMG; truncate -s 64M $IMG
		mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
		mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
		before=$(dmesg | grep -c 'fs/iomap/iter.c:39')
		"$BIN" "$M"/f "$mode" "${RA_SECONDS:-20}" || fail "$tag run"
		after=$(dmesg | grep -c 'fs/iomap/iter.c:39')
		if [ "$after" = "$before" ]; then
			echo "PASS: $tag"
		else
			fail "$tag: WARNING in iomap_iter"
		fi
		umount "$M"
		run_ntfsck $IMG "ra-$mode-c$cs"
	done
done
rm -f $IMG
dmesg | grep -A20 'fs/iomap/iter.c:39' | head -30
dmesg_check
echo "### done"
