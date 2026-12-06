# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash # run by run_guest_script.sh, which sources no shebang
# Guest script (run with run_guest_script.sh): a shrinking truncate that
# fails with EDQUOT can leave extents past the new EOF. btrfs_setsize()
# calls truncate_setsize() first; btrfs_truncate() then writes back the
# dirty block at the new EOF, and the completion of that ordered extent
# lowers disk_i_size to the new size; btrfs_start_transaction() then fails
# on the qgroup limit, nothing is dropped and i_size is reset to the lowered
# disk_i_size. A later buffered write past that EOF is marked
# EXTENT_DELALLOC_NEW without a look at the extent items ("there can't be
# any extents following eof"), so its whole length is added to nbytes while
# the old extents it replaces are never subtracted: "btrfs check" reports
# "nbytes wrong" (seen in btrfs/232). Each case sets the qgroup limit to
# the referenced bytes plus HEADROOM (HEADROOMS, default 0 to 96 KiB in
# 4 KiB steps), dirties the block at the new EOF, truncates, lifts the
# limit, writes 1 MiB past the new EOF and compares nbytes with the extent
# items. PASS when they agree and check is clean in every case; the case
# list says which headroom made the truncate fail.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1200m tmpfs /mnt
IMG=/mnt/btrfs-trunc-edquot.img
OLD=$((4 << 20))	# file size before the truncate
NEW=100464	# truncate target, inside the block at 98304
edquot=0

run_case() {	# run_case HEADROOM
	local h=$1 tag="headroom=$1" rfer err size blocks ino sum chk
	mark "$tag"
	rm -f $IMG; truncate -s 1G $IMG
	if ! mkfs.btrfs -q -f $IMG >/dev/null || ! mount -o loop $IMG "$M"; then
		fail "$tag mkfs/mount"; return
	fi
	btrfs quota enable "$M" && btrfs quota rescan -w "$M" >/dev/null
	xfs_io -f -c "pwrite -q -S 0xcd 0 $OLD" -c fsync "$M/f"
	sync
	rfer=$(btrfs qgroup show --raw "$M" | awk '$1 == "0/5" { print $2 }')
	btrfs qgroup limit $((rfer + h)) 0/5 "$M"
	# dirty the block that holds the new EOF, so btrfs_truncate() writes it
	if ! err=$(xfs_io -c "pwrite -q -S 0xef $((NEW / 4096 * 4096)) 4096" "$M/f" 2>&1) ||
	   [ -n "$err" ]; then
		echo "$tag: write of the EOF block failed ($err), skipped"
		umount "$M"; return
	fi
	err=$(xfs_io -c "truncate $NEW" "$M/f" 2>&1)
	size=$(stat -c %s "$M/f")
	echo "$tag: truncate: ${err:-ok}, size $size"
	case $err in *"quota exceeded"*) edquot=$((edquot + 1)) ;; esac
	btrfs qgroup limit none 0/5 "$M"
	# a write past the (new) EOF, over the old extent if it is still there
	xfs_io -c "pwrite -q -S 0x11 $(((size + 4095) / 4096 * 4096)) 1M" -c fsync "$M/f"
	sync
	blocks=$(stat -c %b "$M/f")
	ino=$(stat -c %i "$M/f")
	umount "$M"
	sum=$(btrfs inspect-internal dump-tree -t 5 $IMG | awk -v k="key ($ino EXTENT_DATA " '
		index($0, k) { inext = 1; next }
		inext && /extent data disk byte/ { reg = ($5 != 0); next }
		inext && /extent data offset/ { if (reg) s += $6; inext = 0 }
		END { print s + 0 }')
	chk=$(btrfs check --readonly $IMG 2>&1 | grep -E 'nbytes wrong|ERROR' | tr '\n' ' ')
	echo "$tag: stat blocks $blocks ($((blocks * 512)) bytes), extents sum $sum bytes, check: ${chk:-clean}"
	if [ $((blocks * 512)) = "$sum" ] && [ -z "$chk" ]; then
		echo "PASS: $tag: nbytes matches the extents"
	else
		fail "$tag: nbytes $((blocks * 512)) != extents $sum ($chk)"
	fi
}

for h in ${HEADROOMS:-$(seq 0 4096 98304)}; do
	run_case "$h"
done
echo "truncates that failed with EDQUOT: $edquot"
[ "$edquot" -gt 0 ] || fail "no truncate failed with EDQUOT, the case was not reached"
rm -f $IMG
dmesg_check
echo "### done"
