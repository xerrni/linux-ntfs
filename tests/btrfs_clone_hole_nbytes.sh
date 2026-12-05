# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash # run by run_guest_script.sh, which sources no shebang
# Guest script (run with run_guest_script.sh): a reflink whose source range
# starts with a hole drops the destination's extents in that hole before it
# inserts the cloned extent. btrfs_replace_file_extents() drops them in
# rounds of one transaction each when its block reserve runs out (-ENOSPC
# from btrfs_drop_extents()). Suspected bug: the bytes dropped in a round
# that inserts nothing are never subtracted from the inode's nbytes, so
# "btrfs check" reports "nbytes wrong" and stat() reports too many blocks.
# For N in NR_EXTENTS (default "500 3000 12000"): a destination file with N
# separate 4 KiB extents (every other block written), a source file that
# is a hole up to the end of those extents followed by one 4 KiB extent,
# then a reflink of the whole source over the destination. Each case
# prints the destination's blocks from stat() and the sum of its extents,
# then runs "btrfs check". PASS when both agree and check is clean.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1200m tmpfs /mnt
IMG=/mnt/btrfs-clone-hole.img

run_case() {	# run_case N
	local n=$1 tag="extents=$1" len out blocks ino sum chk
	mark "$tag"
	rm -f $IMG; truncate -s 1G $IMG
	if ! mkfs.btrfs -q -f $IMG >/dev/null || ! mount -o loop $IMG "$M"; then
		fail "$tag mkfs/mount"; return
	fi
	len=$((n * 8192))
	# destination: N separate 4 KiB extents, every other block written
	python3 - "$M/dst" "$len" <<'EOF'
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT, 0o644)
buf = b"\xcd" * 4096
for off in range(0, int(sys.argv[2]), 8192):
    os.pwrite(fd, buf, off)
os.fsync(fd)
os.close(fd)
EOF
	# source: a hole up to the end of the destination's extents, then one
	# 4 KiB extent
	xfs_io -f -c "pwrite -q -S 0xab $len 4096" -c fsync "$M/src"
	sync
	echo "$tag: before: $(stat -c 'size %s blocks %b' "$M/dst")"
	if ! out=$(xfs_io -c "reflink $M/src 0 0 $((len + 4096))" "$M/dst" 2>&1); then
		fail "$tag reflink: $out"; umount "$M"; return
	fi
	sync
	blocks=$(stat -c %b "$M/dst")
	ino=$(stat -c %i "$M/dst")
	umount "$M"
	# bytes of the destination's extent items that point to disk extents
	sum=$(btrfs inspect-internal dump-tree -t 5 $IMG | awk -v k="key ($ino EXTENT_DATA " '
		index($0, k) { inext = 1; next }
		inext && /extent data disk byte/ { reg = ($5 != 0); next }
		inext && /extent data offset/ { if (reg) s += $7; inext = 0 }
		END { print s + 0 }')
	chk=$(btrfs check --readonly $IMG 2>&1 | grep -E 'nbytes wrong|ERROR' | tr '\n' ' ')
	echo "$tag: after: stat blocks $blocks ($((blocks * 512)) bytes), extents sum $sum bytes, check: ${chk:-clean}"
	if [ $((blocks * 512)) = "$sum" ] && [ -z "$chk" ]; then
		echo "PASS: $tag: nbytes matches the extents"
	else
		fail "$tag: nbytes $((blocks * 512)) != extents $sum ($chk)"
	fi
}

for n in ${NR_EXTENTS:-500 3000 12000}; do
	run_case "$n"
done
rm -f $IMG
dmesg_check
echo "### done"
